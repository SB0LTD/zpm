//! Pictures from SVG text: a safe part of it. Paths, shapes, groups,
//! transforms, `use` within the picture, strokes with dashes, linear and
//! radial gradients, markers, clips, simple style sheets and text.
//!
//! Scripts, pictures in the picture, filters, masks, patterns, animation and
//! every address outside the text are left out; `Doc.left_out` says so. No
//! entity is ever defined, nothing is loaded. All room is the caller's, and
//! drawing goes on in steps of counted work, so that no text can stop the
//! screen.
const std = @import("std");
const color = @import("color.sig");
const rd = @import("reader.sig");

pub const Error = rd.Error;
pub const Fault = rd.Fault;
pub const max_source = 256 * 1024;
const NONE: u32 = 0xFFFF_FFFF;

pub const Glyphs = struct {
    ctx: *anyopaque,
    /// How wide `text` is at `size`, and its outline, line by line, with the
    /// beginning of the text at (0, 0) and y down, given to `add`.
    run: *const fn (ctx: *anyopaque, text: []const u8, size: f32, look: Look, out: ?Pen) f32,
    pub const Look = struct { bold: bool = false, italic: bool = false, mono: bool = false };
    pub const Pen = struct { ctx: *anyopaque, line: *const fn (ctx: *anyopaque, x0: f32, y0: f32, x1: f32, y1: f32) void };
};

const Matrix = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    fn mul(s: Matrix, o: Matrix) Matrix {
        return .{ .a = s.a * o.a + s.c * o.b, .b = s.b * o.a + s.d * o.b, .c = s.a * o.c + s.c * o.d, .d = s.b * o.c + s.d * o.d, .e = s.a * o.e + s.c * o.f + s.e, .f = s.b * o.e + s.d * o.f + s.f };
    }
    fn apply(m: Matrix, x: f32, y: f32) Point {
        return .{ .x = m.a * x + m.c * y + m.e, .y = m.b * x + m.d * y + m.f };
    }
    fn scale(m: Matrix) f32 {
        return @sqrt(@abs(m.a * m.d - m.b * m.c));
    }
    fn invert(m: Matrix) ?Matrix {
        const det = m.a * m.d - m.b * m.c;
        if (!(@abs(det) > 1e-12)) return null;
        const i = 1 / det;
        return .{ .a = m.d * i, .b = -m.b * i, .c = -m.c * i, .d = m.a * i, .e = (m.c * m.f - m.d * m.e) * i, .f = (m.b * m.e - m.a * m.f) * i };
    }
    fn sane(m: Matrix) bool {
        inline for (.{ "a", "b", "c", "d", "e", "f" }) |n| {
            const v = @field(m, n);
            if (!std.math.isFinite(v) or @abs(v) > 1e7) return false;
        }
        return true;
    }
};
const Point = struct { x: f32, y: f32 };

const Tag = enum(u8) {
    svg, g, a, symbol, use, defs, path, rect, circle, ellipse, line, polyline, polygon, text, tspan, clipPath, linearGradient, radialGradient, stop, marker, style, title, desc, metadata, @"switch",
    /// Known, and left out.
    image, script, foreignObject, filter, mask, pattern, animate, textPath,
    /// Text between tags.
    chars,
    other,
};

const Node = struct { tag: Tag, first_attr: u32 = 0, n_attrs: u16 = 0, child: u32 = NONE, next: u32 = NONE, text: []const u8 = "", class: []const u8 = "", id: []const u8 = "", css: []const u8 = "" };
const Attr = struct { name: []const u8, value: []const u8 };
const Rule = struct { kind: enum { any, tag, class, id }, name: []const u8, body: []const u8 };

const Verb = enum(u8) { move, line, cubic, close };

const Paint = union(enum) { none, solid: color.Rgba, server: u32 };
const Shape = struct {
    verb: u32,
    n_verbs: u32,
    point: u32,
    m: Matrix,
    fill: Paint = .none,
    fill_a: f32 = 1,
    stroke: Paint = .none,
    stroke_a: f32 = 1,
    width: f32 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter: f32 = 4,
    dash: [8]f32 = @splat(0),
    dashes: u8 = 0,
    offset: f32 = 0,
    even_odd: bool = false,
    clip: u32 = NONE,
    box: [4]f32 = .{ 0, 0, 0, 0 },
};
const Cap = enum { butt, round, square };
const Join = enum { miter, round, bevel };
/// The shapes of a clip lie after each other; `outer` is a clip around it.
const Clip = struct { first: u32, count: u32, outer: u32 };
const Stop = struct { at: f32, c: [4]f32 };
const Server = struct {
    radial: bool,
    boxed: bool,
    m: Matrix,
    p: [6]f32,
    spread: enum { pad, repeat, reflect },
    first: u32,
    count: u32,
};

pub const LeftOut = packed struct(u8) { pictures: bool = false, scripts: bool = false, filters: bool = false, html: bool = false, animation: bool = false, addresses: bool = false, patterns: bool = false, _: u1 = 0 };

const max_nodes = 12000;
const max_shapes = 6000;
const max_points = 120_000;

/// A picture that was read, ready to be drawn at any size.
pub const Doc = struct {
    w: f32,
    h: f32,
    left_out: LeftOut,

    nodes: [max_nodes]Node,
    n_nodes: usize,
    attrs: [36000]Attr,
    n_attrs: usize,
    rules: [160]Rule,
    n_rules: usize,
    shapes: [max_shapes]Shape,
    n_shapes: usize,
    verbs: [max_points]Verb,
    n_verbs: usize,
    points: [max_points]Point,
    n_points: usize,
    clips: [400]Clip,
    n_clips: usize,
    clip_shapes: [1200]Shape,
    n_clip_shapes: usize,
    servers: [200]Server,
    n_servers: usize,
    stops: [1200]Stop,
    n_stops: usize,
    ids: [2048]u32,
    text: [32 * 1024]u8,
    n_text: usize,
    /// Text and values with entities taken out.
    kept: [32 * 1024]u8,
    n_kept: usize,
    visits: usize,
    root: u32,
};

const Style = struct {
    fill: Paint = .{ .solid = .{ .rgb = 0 } },
    fill_a: f32 = 1,
    stroke: Paint = .none,
    stroke_a: f32 = 1,
    opacity: f32 = 1,
    width: f32 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter: f32 = 4,
    dash: [8]f32 = @splat(0),
    dashes: u8 = 0,
    offset: f32 = 0,
    even_odd: bool = false,
    clip_even_odd: bool = false,
    color: color.Rgba = .{ .rgb = 0 },
    size: f32 = 16,
    look: Glyphs.Look = .{},
    anchor: enum { start, middle, end } = .start,
    base: enum { alphabetic, middle, top } = .alphabetic,
    shown: bool = true,
    visible: bool = true,
    clip: []const u8 = "",
    markers: [3][]const u8 = .{ "", "", "" },
};

// ── Reading the tags ────────────────────────────────────────────────────────

/// Reads `src`, which must stay where it is as long as the picture is used.
pub fn read(d: *Doc, src: []const u8, glyphs: Glyphs, fault: *Fault) Error!void {
    fault.* = .{};
    d.w = 0;
    d.h = 0;
    d.left_out = .{};
    inline for (.{ "n_nodes", "n_attrs", "n_rules", "n_shapes", "n_verbs", "n_points", "n_clips", "n_clip_shapes", "n_servers", "n_stops", "n_text", "n_kept", "visits" }) |n| @field(d, n) = 0;
    @memset(&d.ids, NONE);
    build(d, src, glyphs, fault) catch |e| {
        if (e == error.TooLarge) fault.* = .{ .what = "the picture is too large to draw" };
        d.n_shapes = 0;
        return e;
    };
}

const Tags = struct {
    r: rd.Reader,
    d: *Doc,

    fn name(t: *Tags) []const u8 {
        const r = &t.r;
        const from = r.at;
        while (!r.end()) : (r.at += 1) switch (r.src[r.at]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', ':', '.', 0x80...0xFF => {},
            else => break,
        };
        const s = r.src[from..r.at];
        return if (std.mem.startsWith(u8, s, "svg:")) s[4..] else s;
    }
    fn space(t: *Tags) void {
        while (!t.r.end() and std.ascii.isWhitespace(t.r.src[t.r.at])) t.r.at += 1;
    }
    fn skipTo(t: *Tags, s: []const u8, what: []const u8) Error!void {
        const e = std.mem.findPos(u8, t.r.src, t.r.at, s) orelse return t.r.bad(what);
        t.r.at = e + s.len;
    }

    /// Entities in a value: the text itself when there are none.
    fn plain(t: *Tags, s: []const u8) Error![]const u8 {
        if (std.mem.findScalar(u8, s, '&') == null) return s;
        const d = t.d;
        const from = d.n_kept;
        if (from + s.len > d.kept.len) return error.TooLarge;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '&') if (std.mem.findScalar(u8, s[i..@min(s.len, i + 12)], ';')) |e| {
                const w = s[i + 1 .. i + e];
                const cp: ?u21 = if (std.mem.eql(u8, w, "lt")) '<' else if (std.mem.eql(u8, w, "gt")) '>' else if (std.mem.eql(u8, w, "amp")) '&' else if (std.mem.eql(u8, w, "quot")) '"' else if (std.mem.eql(u8, w, "apos")) '\'' else if (std.mem.eql(u8, w, "nbsp")) 0xA0 else if (w.len > 2 and w[0] == '#' and w[1] == 'x') std.fmt.parseInt(u21, w[2..], 16) catch null else if (w.len > 1 and w[0] == '#') std.fmt.parseInt(u21, w[1..], 10) catch null else null;
                if (cp) |c| if (c != 0 and std.unicode.utf8ValidCodepoint(c)) {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &b) catch 0;
                    @memcpy(d.kept[d.n_kept..][0..n], b[0..n]);
                    d.n_kept += n;
                    i += e + 1;
                    continue;
                };
            };
            d.kept[d.n_kept] = s[i];
            d.n_kept += 1;
            i += 1;
        }
        return d.kept[from..d.n_kept];
    }

    fn tree(t: *Tags) Error!void {
        const r = &t.r;
        const d = t.d;
        var stack: [64]u32 = undefined;
        var names: [64][]const u8 = undefined;
        var last: [64]u32 = undefined;
        var depth: usize = 0;
        while (true) {
            const from = r.at;
            const lt = std.mem.findScalarPos(u8, r.src, r.at, '<') orelse r.src.len;
            if (depth > 0 and lt > from) {
                const parent = d.nodes[stack[depth - 1]].tag;
                if (parent == .style) {
                    try t.sheet(r.src[from..lt]);
                } else if (parent == .text or parent == .tspan) {
                    try t.child(&stack, &last, depth, .{ .tag = .chars, .text = try t.plain(r.src[from..lt]) });
                }
            }
            if (lt == r.src.len) break;
            r.at = lt;
            if (r.take("<!--")) {
                try t.skipTo("-->", "a comment is not closed");
                continue;
            }
            if (r.take("<![CDATA[")) {
                const a = r.at;
                try t.skipTo("]]>", "a CDATA part is not closed");
                if (depth > 0 and d.nodes[stack[depth - 1]].tag == .style) try t.sheet(r.src[a .. r.at - 3]);
                continue;
            }
            if (r.take("<?")) {
                try t.skipTo("?>", "an instruction is not closed");
                continue;
            }
            if (r.take("<!")) {
                const e = std.mem.findAnyPos(u8, r.src, r.at, "[>") orelse return r.bad("a declaration is not closed");
                if (r.src[e] == '[') return r.bad("a document type of its own is not allowed");
                r.at = e + 1;
                continue;
            }
            if (r.take("</")) {
                const n = t.name();
                t.space();
                if (!r.take(">")) return r.bad("a closing tag is not complete");
                if (depth == 0 or !std.mem.eql(u8, names[depth - 1], n)) return r.badAt(lt, "this closing tag does not belong to the open one");
                depth -= 1;
                if (depth == 0) return;
                continue;
            }
            r.at += 1;
            const n = t.name();
            if (n.len == 0) return r.badAt(lt, "a tag without a name");
            if (d.n_nodes == max_nodes) return error.TooLarge;
            var node: Node = .{ .tag = std.meta.stringToEnum(Tag, n) orelse if (std.mem.startsWith(u8, n, "animate") or std.mem.eql(u8, n, "set")) .animate else .other, .first_attr = @intCast(d.n_attrs) };
            if (node.tag == .chars) node.tag = .other;
            switch (node.tag) {
                .image => d.left_out.pictures = true,
                .script => d.left_out.scripts = true,
                .filter, .mask => d.left_out.filters = true,
                .foreignObject => d.left_out.html = true,
                .animate => d.left_out.animation = true,
                .pattern => d.left_out.patterns = true,
                else => {},
            }
            while (true) {
                t.space();
                if (r.end()) return r.badAt(lt, "a tag is not closed");
                if (r.peek(0) == '>' or r.peek(0) == '/') break;
                const a = t.name();
                if (a.len == 0) return r.bad("this is not an attribute");
                t.space();
                if (!r.take("=")) return r.bad("an attribute has no value");
                t.space();
                const q = r.peek(0);
                if (q != '"' and q != '\'') return r.bad("the value of an attribute is not in quotes");
                const e = std.mem.findScalarPos(u8, r.src, r.at + 1, q) orelse return r.bad("the value of an attribute is not closed");
                const v = try t.plain(r.src[r.at + 1 .. e]);
                r.at = e + 1;
                if (std.mem.startsWith(u8, a, "on")) {
                    d.left_out.scripts = true;
                    continue;
                }
                if (std.mem.eql(u8, a, "class")) {
                    node.class = v;
                } else if (std.mem.eql(u8, a, "id")) {
                    node.id = v;
                } else if (std.mem.eql(u8, a, "style")) {
                    node.css = v;
                } else {
                    if (d.n_attrs == d.attrs.len or node.n_attrs == 200) return error.TooLarge;
                    d.attrs[d.n_attrs] = .{ .name = if (std.mem.eql(u8, a, "xlink:href")) "href" else a, .value = v };
                    d.n_attrs += 1;
                    node.n_attrs += 1;
                }
            }
            const alone = r.take("/");
            if (!r.take(">")) return r.bad("a tag is not closed");
            const i: u32 = @intCast(d.n_nodes);
            if (depth == 0) {
                if (node.tag != .svg) return r.badAt(lt, "the picture does not begin with an svg tag");
                d.nodes[i] = node;
                d.n_nodes += 1;
                d.root = i;
                if (alone) return;
            } else try t.child(&stack, &last, depth, node);
            if (node.id.len > 0) markIn(d, i);
            if (alone) continue;
            if (depth == stack.len) return error.TooLarge;
            stack[depth] = i;
            names[depth] = n;
            last[depth] = NONE;
            depth += 1;
        }
        return r.bad(if (depth > 0) "the picture is not closed" else "there is no svg tag");
    }

    fn child(t: *Tags, stack: *[64]u32, last: *[64]u32, depth: usize, node: Node) Error!void {
        const d = t.d;
        if (d.n_nodes == max_nodes) return error.TooLarge;
        const i: u32 = @intCast(d.n_nodes);
        d.nodes[i] = node;
        d.n_nodes += 1;
        if (last[depth - 1] == NONE) d.nodes[stack[depth - 1]].child = i else d.nodes[last[depth - 1]].next = i;
        last[depth - 1] = i;
    }

    /// `.a, #b { fill: red }`: single names only, other choices are skipped.
    fn sheet(t: *Tags, s: []const u8) Error!void {
        const d = t.d;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, s, i, '{')) |open| {
            var head = s[i..open];
            while (std.mem.find(u8, head, "*/")) |c| head = head[c + 2 ..];
            const close = std.mem.findScalarPos(u8, s, open, '}') orelse return;
            i = close + 1;
            const h = std.mem.trim(u8, head, " \t\r\n");
            if (h.len > 0 and h[0] == '@') {
                // A block with blocks in it is left out whole.
                var deep: usize = 1;
                var k = open + 1;
                while (k < s.len and deep > 0) : (k += 1) {
                    if (s[k] == '{') deep += 1;
                    if (s[k] == '}') deep -= 1;
                }
                i = k;
                continue;
            }
            var it = std.mem.tokenizeScalar(u8, h, ',');
            while (it.next()) |raw| {
                const x = std.mem.trim(u8, raw, " \t\r\n");
                if (x.len == 0 or std.mem.findAny(u8, x, " >+~[:") != null) continue;
                if (d.n_rules == d.rules.len) return error.TooLarge;
                d.rules[d.n_rules] = .{
                    .kind = switch (x[0]) { '.' => .class, '#' => .id, '*' => .any, else => .tag },
                    .name = if (x[0] == '.' or x[0] == '#') x[1..] else x,
                    .body = s[open + 1 .. close],
                };
                d.n_rules += 1;
            }
        }
    }
};

fn slotOf(d: *const Doc, id: []const u8) usize {
    return std.hash.Wyhash.hash(0, id) % d.ids.len;
}
fn markIn(d: *Doc, i: u32) void {
    var at = slotOf(d, d.nodes[i].id);
    for (0..64) |_| {
        if (d.ids[at] == NONE) {
            d.ids[at] = i;
            return;
        }
        if (std.mem.eql(u8, d.nodes[d.ids[at]].id, d.nodes[i].id)) return;
        at = (at + 1) % d.ids.len;
    }
}
fn find(d: *const Doc, id: []const u8) ?u32 {
    if (id.len == 0) return null;
    var at = slotOf(d, id);
    for (0..64) |_| {
        const i = d.ids[at];
        if (i == NONE) return null;
        if (std.mem.eql(u8, d.nodes[i].id, id)) return i;
        at = (at + 1) % d.ids.len;
    }
    return null;
}

fn attr(d: *const Doc, i: u32, name: []const u8) ?[]const u8 {
    const n = d.nodes[i];
    for (d.attrs[n.first_attr..][0..n.n_attrs]) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
    return null;
}

// ── Values ──────────────────────────────────────────────────────────────────

const Numbers = struct {
    s: []const u8,
    i: usize = 0,

    fn skip(n: *Numbers) void {
        while (n.i < n.s.len and (std.ascii.isWhitespace(n.s[n.i]) or n.s[n.i] == ',')) n.i += 1;
    }
    fn next(n: *Numbers) ?f32 {
        n.skip();
        const from = n.i;
        var i = from;
        const s = n.s;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        var digits = false;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits = true;
        if (i < s.len and s[i] == '.') {
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits = true;
        }
        if (!digits) return null;
        if (i + 1 < s.len and (s[i] == 'e' or s[i] == 'E')) {
            var j = i + 1;
            if (s[j] == '-' or s[j] == '+') j += 1;
            if (j < s.len and std.ascii.isDigit(s[j])) {
                while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
                i = j;
            }
        }
        if (i - from > 60) return null;
        const v = std.fmt.parseFloat(f32, s[from..i]) catch return null;
        n.i = i;
        if (!std.math.isFinite(v)) return null;
        return std.math.clamp(v, -1e7, 1e7);
    }
    /// One digit, 0 or 1, of an arc.
    fn flag(n: *Numbers) ?f32 {
        n.skip();
        if (n.i >= n.s.len or (n.s[n.i] != '0' and n.s[n.i] != '1')) return null;
        n.i += 1;
        return @floatFromInt(n.s[n.i - 1] - '0');
    }
};

/// A length; percents of `whole`.
fn length(s: []const u8, whole: f32, size: f32) ?f32 {
    var n: Numbers = .{ .s = s };
    const v = n.next() orelse return null;
    const u = std.mem.trim(u8, s[n.i..], " \t\r\n");
    if (u.len == 0 or std.mem.eql(u8, u, "px")) return v;
    const units = .{ .{ "%", whole / 100 }, .{ "em", size }, .{ "rem", 16.0 }, .{ "ex", size / 2 }, .{ "pt", 4.0 / 3.0 }, .{ "pc", 16.0 }, .{ "in", 96.0 }, .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "vw", whole / 100 }, .{ "vh", whole / 100 } };
    inline for (units) |x| if (std.mem.eql(u8, u, x[0])) return v * @as(f32, x[1]);
    return v;
}

fn transform(s: []const u8) Matrix {
    var m: Matrix = .{};
    var i: usize = 0;
    var guard: usize = 0;
    while (std.mem.findScalarPos(u8, s, i, '(')) |open| : (guard += 1) {
        if (guard == 64) break;
        const close = std.mem.findScalarPos(u8, s, open, ')') orelse break;
        const name = std.mem.trim(u8, s[i..open], " \t\r\n,");
        i = close + 1;
        var n: Numbers = .{ .s = s[open + 1 .. close] };
        var v: [6]f32 = @splat(0);
        var c: usize = 0;
        while (c < 6) : (c += 1) v[c] = n.next() orelse break;
        const o: Matrix = if (std.mem.eql(u8, name, "translate")) .{ .e = v[0], .f = v[1] } else if (std.mem.eql(u8, name, "scale")) .{ .a = v[0], .d = if (c > 1) v[1] else v[0] } else if (std.mem.eql(u8, name, "matrix") and c == 6) .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] } else if (std.mem.eql(u8, name, "rotate")) blk: {
            const t = v[0] * std.math.pi / 180;
            const turn: Matrix = .{ .a = @cos(t), .b = @sin(t), .c = -@sin(t), .d = @cos(t) };
            break :blk (Matrix{ .e = v[1], .f = v[2] }).mul(turn).mul(.{ .e = -v[1], .f = -v[2] });
        } else if (std.mem.eql(u8, name, "skewX")) .{ .c = @tan(v[0] * std.math.pi / 180) } else if (std.mem.eql(u8, name, "skewY")) .{ .b = @tan(v[0] * std.math.pi / 180) } else .{};
        m = m.mul(o);
        if (!m.sane()) return .{ .a = 0, .d = 0 };
    }
    return m;
}

/// `#name` of `url(#name)` or `#name`; an address elsewhere is refused.
fn local(d: *Doc, s0: []const u8) []const u8 {
    var s = std.mem.trim(u8, s0, " \t\r\n");
    if (std.mem.startsWith(u8, s, "url(")) {
        const e = std.mem.findScalar(u8, s, ')') orelse return "";
        s = std.mem.trim(u8, s[4..e], " \t'\"");
    }
    if (s.len > 1 and s[0] == '#') return s[1..];
    if (s.len > 0 and !std.mem.eql(u8, s, "none")) d.left_out.addresses = true;
    return "";
}

const Build = struct {
    d: *Doc,
    glyphs: Glyphs,

    fn paint(b: *Build, s0: []const u8, st: *const Style) ?Paint {
        const s = std.mem.trim(u8, s0, " \t\r\n");
        if (std.mem.eql(u8, s, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(s, "currentColor")) return .{ .solid = st.color };
        if (std.mem.startsWith(u8, s, "url(")) {
            const id = local(b.d, s);
            if (find(b.d, id)) |i| if (b.d.nodes[i].tag == .linearGradient or b.d.nodes[i].tag == .radialGradient) return .{ .server = i };
            const e = std.mem.findScalar(u8, s, ')') orelse return .none;
            return if (color.parse(s[e + 1 ..])) |c| .{ .solid = c } else .none;
        }
        return if (color.parse(s)) |c| .{ .solid = c } else null;
    }

    fn set(b: *Build, st: *Style, name: []const u8, v0: []const u8) void {
        var v = std.mem.trim(u8, v0, " \t\r\n");
        if (std.mem.endsWith(u8, v, "!important")) v = std.mem.trim(u8, v[0 .. v.len - 10], " ");
        if (std.mem.eql(u8, v, "inherit") or v.len == 0) return;
        const P = enum { fill, stroke, @"stroke-width", @"stroke-linecap", @"stroke-linejoin", @"stroke-miterlimit", @"stroke-dasharray", @"stroke-dashoffset", @"fill-rule", @"clip-rule", opacity, @"fill-opacity", @"stroke-opacity", color, @"font-size", @"font-weight", @"font-style", @"font-family", font, @"text-anchor", @"dominant-baseline", @"alignment-baseline", display, visibility, @"clip-path", @"marker-start", @"marker-mid", @"marker-end", marker, filter, mask };
        const p = std.meta.stringToEnum(P, name) orelse return;
        const share = struct {
            fn of(s: []const u8, was: f32) f32 {
                return std.math.clamp(length(s, 1, 0) orelse was, 0, 1);
            }
        }.of;
        switch (p) {
            .fill => st.fill = b.paint(v, st) orelse st.fill,
            .stroke => st.stroke = b.paint(v, st) orelse st.stroke,
            .@"stroke-width" => st.width = std.math.clamp(length(v, 100, st.size) orelse st.width, 0, 1e5),
            .@"stroke-linecap" => st.cap = std.meta.stringToEnum(Cap, v) orelse st.cap,
            .@"stroke-linejoin" => st.join = std.meta.stringToEnum(Join, v) orelse .miter,
            .@"stroke-miterlimit" => st.miter = std.math.clamp(length(v, 1, 0) orelse 4, 1, 1000),
            .@"stroke-dasharray" => {
                var n: Numbers = .{ .s = v };
                st.dashes = 0;
                var sum: f32 = 0;
                while (st.dashes < 8) {
                    const x = n.next() orelse break;
                    while (n.i < v.len and (std.ascii.isAlphabetic(v[n.i]) or v[n.i] == '%')) n.i += 1;
                    st.dash[st.dashes] = @max(0, x);
                    sum += @max(0, x);
                    st.dashes += 1;
                }
                // An odd list counts twice.
                if (st.dashes % 2 == 1 and st.dashes <= 4) {
                    for (0..st.dashes) |i| st.dash[st.dashes + i] = st.dash[i];
                    st.dashes *= 2;
                } else st.dashes -= st.dashes % 2;
                if (sum <= 0) st.dashes = 0;
            },
            .@"stroke-dashoffset" => st.offset = length(v, 100, st.size) orelse 0,
            .@"fill-rule" => st.even_odd = std.mem.eql(u8, v, "evenodd"),
            .@"clip-rule" => st.clip_even_odd = std.mem.eql(u8, v, "evenodd"),
            .opacity => st.opacity *= share(v, 1),
            .@"fill-opacity" => st.fill_a = share(v, st.fill_a),
            .@"stroke-opacity" => st.stroke_a = share(v, st.stroke_a),
            .color => st.color = color.parse(v) orelse st.color,
            .@"font-size" => st.size = std.math.clamp(length(v, st.size, st.size) orelse st.size, 0, 2000),
            .@"font-weight" => st.look.bold = std.mem.startsWith(u8, v, "bold") or (v.len == 3 and v[0] >= '6' and v[0] <= '9'),
            .@"font-style" => st.look.italic = !std.mem.eql(u8, v, "normal"),
            .@"font-family" => st.look.mono = std.ascii.findIgnoreCase(v, "mono") != null or std.ascii.findIgnoreCase(v, "courier") != null or std.ascii.findIgnoreCase(v, "consolas") != null,
            .font => {
                // `bold 14px serif`
                st.look.bold = std.mem.find(u8, v, "bold") != null;
                st.look.italic = std.mem.find(u8, v, "italic") != null;
                st.look.mono = std.ascii.findIgnoreCase(v, "mono") != null;
                var it = std.mem.tokenizeAny(u8, v, " /");
                while (it.next()) |w| if (std.ascii.isDigit(w[0]) and std.mem.endsWith(u8, w, "px")) {
                    st.size = std.math.clamp(length(w, st.size, st.size) orelse st.size, 0, 2000);
                    break;
                };
            },
            .@"text-anchor" => st.anchor = std.meta.stringToEnum(@TypeOf(st.anchor), v) orelse st.anchor,
            .@"dominant-baseline", .@"alignment-baseline" => st.base = if (std.mem.eql(u8, v, "middle") or std.mem.eql(u8, v, "central")) .middle else if (std.mem.find(u8, v, "hanging") != null or std.mem.find(u8, v, "before") != null) .top else .alphabetic,
            .display => st.shown = !std.mem.eql(u8, v, "none"),
            .visibility => st.visible = std.mem.eql(u8, v, "visible"),
            .@"clip-path" => st.clip = if (std.mem.eql(u8, v, "none")) "" else local(b.d, v),
            .@"marker-start" => st.markers[0] = local(b.d, v),
            .@"marker-mid" => st.markers[1] = local(b.d, v),
            .@"marker-end" => st.markers[2] = local(b.d, v),
            .marker => st.markers = @splat(local(b.d, v)),
            .filter, .mask => if (!std.mem.eql(u8, v, "none")) {
                b.d.left_out.filters = true;
            },
        }
    }
    fn declarations(b: *Build, st: *Style, s: []const u8) void {
        var it = std.mem.tokenizeScalar(u8, s, ';');
        while (it.next()) |x| {
            const c = std.mem.findScalar(u8, x, ':') orelse continue;
            b.set(st, std.mem.trim(u8, x[0..c], " \t\r\n"), x[c + 1 ..]);
        }
    }

    fn styleOf(b: *Build, i: u32, from: Style) Style {
        const d = b.d;
        var st = from;
        st.opacity = 1;
        st.clip = "";
        const n = d.nodes[i];
        // `color` first: others may speak of it.
        if (attr(d, i, "color")) |v| b.set(&st, "color", v);
        for (d.attrs[n.first_attr..][0..n.n_attrs]) |a| b.set(&st, a.name, a.value);
        for ([_]@FieldType(Rule, "kind"){ .any, .tag, .class, .id }) |k| for (d.rules[0..d.n_rules]) |r| {
            if (r.kind != k) continue;
            const hit = switch (k) {
                .any => true,
                .tag => std.mem.eql(u8, r.name, @tagName(n.tag)),
                .id => n.id.len > 0 and std.mem.eql(u8, r.name, n.id),
                .class => blk: {
                    var it = std.mem.tokenizeAny(u8, n.class, " \t\r\n");
                    while (it.next()) |c| if (std.mem.eql(u8, c, r.name)) break :blk true;
                    break :blk false;
                },
            };
            if (hit) b.declarations(&st, r.body);
        };
        b.declarations(&st, n.css);
        st.opacity *= from.opacity;
        return st;
    }

    // ── From tags to shapes ─────────────────────────────────────────────────

    const View = struct { w: f32, h: f32 };

    fn visit(b: *Build, i: u32, m0: Matrix, up: Style, view: View, clip0: u32, depth: usize) Error!void {
        const d = b.d;
        d.visits += 1;
        if (d.visits > 40000 or depth > 40) return error.TooLarge;
        const n = d.nodes[i];
        switch (n.tag) {
            .svg, .g, .a, .use, .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .text, .@"switch", .symbol => {},
            else => return,
        }
        const st = b.styleOf(i, up);
        if (!st.shown or st.opacity <= 0) return;
        var m = m0;
        if (attr(d, i, "transform")) |t| m = m.mul(transform(t));
        if (!m.sane()) return;
        var clip = clip0;
        if (st.clip.len > 0) clip = try b.clipOf(st.clip, i, m, clip0, view, depth) orelse return;
        switch (n.tag) {
            .g, .a, .@"switch" => {
                var c = n.child;
                while (c != NONE) : (c = d.nodes[c].next) {
                    const before = d.visits;
                    try b.visit(c, m, st, view, clip, depth + 1);
                    if (n.tag == .@"switch" and d.visits > before + 1) break;
                }
            },
            .svg, .symbol => {
                const x = length(attr(d, i, "x") orelse "0", view.w, st.size) orelse 0;
                const y = length(attr(d, i, "y") orelse "0", view.h, st.size) orelse 0;
                const w = length(attr(d, i, "width") orelse "100%", view.w, st.size) orelse view.w;
                const h = length(attr(d, i, "height") orelse "100%", view.h, st.size) orelse view.h;
                if (depth > 0) m = m.mul(.{ .e = x, .f = y });
                try b.inside(i, m, st, if (depth > 0) .{ .w = w, .h = h } else view, clip, depth);
            },
            .use => {
                const at = find(d, local(d, attr(d, i, "href") orelse "")) orelse return;
                m = m.mul(.{ .e = length(attr(d, i, "x") orelse "0", view.w, st.size) orelse 0, .f = length(attr(d, i, "y") orelse "0", view.h, st.size) orelse 0 });
                if (d.nodes[at].tag == .symbol or d.nodes[at].tag == .svg) {
                    const inner = b.styleOf(at, st);
                    return b.inside(at, m, inner, .{ .w = length(attr(d, i, "width") orelse attr(d, at, "width") orelse "100%", view.w, st.size) orelse view.w, .h = length(attr(d, i, "height") orelse attr(d, at, "height") orelse "100%", view.h, st.size) orelse view.h }, clip, depth);
                }
                try b.visit(at, m, st, view, clip, depth + 1);
            },
            .text => try b.words(i, m, st, view, clip),
            else => {
                const s = try b.outline(i, m, st, view) orelse return;
                try b.finish(s, st, clip);
                if (n.tag == .path or n.tag == .line or n.tag == .polyline or n.tag == .polygon) try b.markers(s, m, st, view, clip, depth);
            },
        }
    }

    /// The children of an svg or a symbol, with its view box fitted in.
    fn inside(b: *Build, i: u32, m0: Matrix, st: Style, view0: View, clip: u32, depth: usize) Error!void {
        const d = b.d;
        var view = view0;
        const m = m0.mul(fitted(d, i, &view) orelse return);
        if (!m.sane()) return;
        var c = d.nodes[i].child;
        while (c != NONE) : (c = d.nodes[c].next) try b.visit(c, m, st, view, clip, depth + 1);
    }

    fn finish(b: *Build, s0: Shape, st: Style, clip: u32) Error!void {
        const d = b.d;
        var s = s0;
        if (!st.visible) return;
        s.fill = try b.server(st.fill, s);
        s.fill_a = st.fill_a * st.opacity;
        s.stroke = if (st.width > 0) try b.server(st.stroke, s) else .none;
        s.stroke_a = st.stroke_a * st.opacity;
        s.width = st.width;
        s.cap = st.cap;
        s.join = st.join;
        s.miter = st.miter;
        s.dash = st.dash;
        s.dashes = st.dashes;
        s.offset = st.offset;
        s.even_odd = st.even_odd;
        s.clip = clip;
        if (s.fill == .none and s.stroke == .none) return;
        if (d.n_shapes == max_shapes) return error.TooLarge;
        d.shapes[d.n_shapes] = s;
        d.n_shapes += 1;
    }

    fn add(b: *Build, v: Verb, p: []const Point) Error!void {
        const d = b.d;
        if (d.n_verbs == max_points or d.n_points + p.len > max_points) return error.TooLarge;
        d.verbs[d.n_verbs] = v;
        d.n_verbs += 1;
        @memcpy(d.points[d.n_points..][0..p.len], p);
        d.n_points += p.len;
    }

    fn outline(b: *Build, i: u32, m: Matrix, st: Style, view: View) Error!?Shape {
        const d = b.d;
        const from_v = d.n_verbs;
        const from_p = d.n_points;
        const q = struct {
            d: *const Doc,
            i: u32,
            size: f32,
            view: View,
            fn x(s: @This(), name: []const u8) f32 {
                return length(attr(s.d, s.i, name) orelse return 0, s.view.w, s.size) orelse 0;
            }
            fn y(s: @This(), name: []const u8) f32 {
                return length(attr(s.d, s.i, name) orelse return 0, s.view.h, s.size) orelse 0;
            }
        }{ .d = d, .i = i, .size = st.size, .view = view };
        switch (d.nodes[i].tag) {
            .rect => {
                const x = q.x("x");
                const y = q.y("y");
                const w = q.x("width");
                const h = q.y("height");
                if (w <= 0 or h <= 0) return null;
                var rx = q.x("rx");
                var ry = q.y("ry");
                if (attr(d, i, "rx") == null) rx = ry;
                if (attr(d, i, "ry") == null) ry = rx;
                rx = std.math.clamp(rx, 0, w / 2);
                ry = std.math.clamp(ry, 0, h / 2);
                if (rx == 0 or ry == 0) {
                    try b.add(.move, &.{.{ .x = x, .y = y }});
                    for ([_]Point{ .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } }) |p| try b.add(.line, &.{p});
                } else {
                    const k = 0.5523;
                    try b.add(.move, &.{.{ .x = x + rx, .y = y }});
                    try b.add(.line, &.{.{ .x = x + w - rx, .y = y }});
                    try b.add(.cubic, &.{ .{ .x = x + w - rx + rx * k, .y = y }, .{ .x = x + w, .y = y + ry - ry * k }, .{ .x = x + w, .y = y + ry } });
                    try b.add(.line, &.{.{ .x = x + w, .y = y + h - ry }});
                    try b.add(.cubic, &.{ .{ .x = x + w, .y = y + h - ry + ry * k }, .{ .x = x + w - rx + rx * k, .y = y + h }, .{ .x = x + w - rx, .y = y + h } });
                    try b.add(.line, &.{.{ .x = x + rx, .y = y + h }});
                    try b.add(.cubic, &.{ .{ .x = x + rx - rx * k, .y = y + h }, .{ .x = x, .y = y + h - ry + ry * k }, .{ .x = x, .y = y + h - ry } });
                    try b.add(.line, &.{.{ .x = x, .y = y + ry }});
                    try b.add(.cubic, &.{ .{ .x = x, .y = y + ry - ry * k }, .{ .x = x + rx - rx * k, .y = y }, .{ .x = x + rx, .y = y } });
                }
                try b.add(.close, &.{});
            },
            .circle, .ellipse => {
                const circle = d.nodes[i].tag == .circle;
                const x = q.x("cx");
                const y = q.y("cy");
                const rx = q.x(if (circle) "r" else "rx");
                const ry = if (circle) rx else q.y("ry");
                if (rx <= 0 or ry <= 0) return null;
                const kx = rx * 0.5523;
                const ky = ry * 0.5523;
                try b.add(.move, &.{.{ .x = x + rx, .y = y }});
                try b.add(.cubic, &.{ .{ .x = x + rx, .y = y + ky }, .{ .x = x + kx, .y = y + ry }, .{ .x = x, .y = y + ry } });
                try b.add(.cubic, &.{ .{ .x = x - kx, .y = y + ry }, .{ .x = x - rx, .y = y + ky }, .{ .x = x - rx, .y = y } });
                try b.add(.cubic, &.{ .{ .x = x - rx, .y = y - ky }, .{ .x = x - kx, .y = y - ry }, .{ .x = x, .y = y - ry } });
                try b.add(.cubic, &.{ .{ .x = x + kx, .y = y - ry }, .{ .x = x + rx, .y = y - ky }, .{ .x = x + rx, .y = y } });
                try b.add(.close, &.{});
            },
            .line => {
                try b.add(.move, &.{.{ .x = q.x("x1"), .y = q.y("y1") }});
                try b.add(.line, &.{.{ .x = q.x("x2"), .y = q.y("y2") }});
            },
            .polyline, .polygon => {
                var n: Numbers = .{ .s = attr(d, i, "points") orelse return null };
                var first = true;
                while (n.next()) |x| {
                    const y = n.next() orelse break;
                    try b.add(if (first) .move else .line, &.{.{ .x = x, .y = y }});
                    first = false;
                }
                if (first) return null;
                if (d.nodes[i].tag == .polygon) try b.add(.close, &.{});
            },
            .path => try b.pathData(attr(d, i, "d") orelse return null),
            else => return null,
        }
        if (d.n_verbs == from_v) return null;
        var s: Shape = .{ .verb = @intCast(from_v), .n_verbs = @intCast(d.n_verbs - from_v), .point = @intCast(from_p), .m = m };
        s.box = boxOf(d.points[from_p..d.n_points]);
        return s;
    }

    fn pathData(b: *Build, data: []const u8) Error!void {
        var n: Numbers = .{ .s = data };
        var cur: Point = .{ .x = 0, .y = 0 };
        var start = cur;
        var ctl = cur;
        var was: u8 = 0;
        var cmd: u8 = 0;
        var open = false;
        while (true) {
            n.skip();
            if (n.i >= n.s.len) return;
            if (std.ascii.isAlphabetic(n.s[n.i])) {
                cmd = n.s[n.i];
                n.i += 1;
            } else if (cmd == 'M') cmd = 'L' else if (cmd == 'm') cmd = 'l' else if (cmd == 0 or cmd == 'z' or cmd == 'Z') return;
            const rel = std.ascii.isLower(cmd);
            const o: Point = if (rel) cur else .{ .x = 0, .y = 0 };
            const up = std.ascii.toUpper(cmd);
            if (up == 'Z') {
                if (open) try b.add(.close, &.{});
                cur = start;
                open = false;
                was = 'Z';
                continue;
            }
            // What is wrong ends the path: what came before is drawn.
            var v: [7]f32 = undefined;
            const need: usize = switch (up) { 'M', 'L', 'T' => 2, 'H', 'V' => 1, 'C' => 6, 'S', 'Q' => 4, 'A' => 7, else => return };
            for (v[0..need], 0..) |*x, k| x.* = (if (up == 'A' and (k == 3 or k == 4)) n.flag() else n.next()) orelse return;
            if (up != 'M' and !open) {
                try b.add(.move, &.{cur});
                start = cur;
                open = true;
            }
            switch (up) {
                'M' => {
                    cur = .{ .x = o.x + v[0], .y = o.y + v[1] };
                    start = cur;
                    try b.add(.move, &.{cur});
                    open = true;
                },
                'L', 'H', 'V' => {
                    cur = switch (up) { 'L' => .{ .x = o.x + v[0], .y = o.y + v[1] }, 'H' => .{ .x = o.x + v[0], .y = cur.y }, else => .{ .x = cur.x, .y = o.y + v[0] } };
                    try b.add(.line, &.{cur});
                },
                'C', 'S' => {
                    const k: usize = if (up == 'C') 2 else 0;
                    const c1: Point = if (up == 'C') .{ .x = o.x + v[0], .y = o.y + v[1] } else if (was == 'C' or was == 'S') .{ .x = 2 * cur.x - ctl.x, .y = 2 * cur.y - ctl.y } else cur;
                    ctl = .{ .x = o.x + v[k], .y = o.y + v[k + 1] };
                    cur = .{ .x = o.x + v[k + 2], .y = o.y + v[k + 3] };
                    try b.add(.cubic, &.{ c1, ctl, cur });
                },
                'Q', 'T' => {
                    const c: Point = if (up == 'Q') .{ .x = o.x + v[0], .y = o.y + v[1] } else if (was == 'Q' or was == 'T') .{ .x = 2 * cur.x - ctl.x, .y = 2 * cur.y - ctl.y } else cur;
                    const k: usize = if (up == 'Q') 2 else 0;
                    const to: Point = .{ .x = o.x + v[k], .y = o.y + v[k + 1] };
                    try b.add(.cubic, &.{ .{ .x = cur.x + (c.x - cur.x) * 2 / 3, .y = cur.y + (c.y - cur.y) * 2 / 3 }, .{ .x = to.x + (c.x - to.x) * 2 / 3, .y = to.y + (c.y - to.y) * 2 / 3 }, to });
                    ctl = c;
                    cur = to;
                },
                'A' => {
                    const to: Point = .{ .x = o.x + v[5], .y = o.y + v[6] };
                    try b.arc(cur, to, @abs(v[0]), @abs(v[1]), v[2], v[3] == 1, v[4] == 1);
                    cur = to;
                },
                else => unreachable,
            }
            was = up;
        }
    }

    fn arc(b: *Build, p: Point, q: Point, rx0: f32, ry0: f32, turn: f32, large: bool, sweep: bool) Error!void {
        if (rx0 == 0 or ry0 == 0) return b.add(.line, &.{q});
        if (p.x == q.x and p.y == q.y) return;
        const t = turn * std.math.pi / 180;
        const cs = @cos(t);
        const sn = @sin(t);
        const dx = (p.x - q.x) / 2;
        const dy = (p.y - q.y) / 2;
        const x1 = cs * dx + sn * dy;
        const y1 = -sn * dx + cs * dy;
        var rx = rx0;
        var ry = ry0;
        const over = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry);
        if (over > 1) {
            rx *= @sqrt(over);
            ry *= @sqrt(over);
        }
        const low = rx * rx * y1 * y1 + ry * ry * x1 * x1;
        const root = @sqrt(@max(0, (rx * rx * ry * ry - low) / @max(low, 1e-20)));
        const k: f32 = if (large == sweep) -root else root;
        const cx1 = k * rx * y1 / ry;
        const cy1 = -k * ry * x1 / rx;
        const cx = cs * cx1 - sn * cy1 + (p.x + q.x) / 2;
        const cy = sn * cx1 + cs * cy1 + (p.y + q.y) / 2;
        const a0 = std.math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx);
        const a1 = std.math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx);
        var span = a1 - a0;
        if (sweep and span < 0) span += 2 * std.math.pi;
        if (!sweep and span > 0) span -= 2 * std.math.pi;
        if (!std.math.isFinite(span + cx + cy)) return b.add(.line, &.{q});
        const steps: usize = @intFromFloat(@ceil(@abs(span) / (std.math.pi / 2.0) - 0.001));
        const each = span / @as(f32, @floatFromInt(@max(1, steps)));
        const h = 4.0 / 3.0 * @tan(each / 4);
        const At = struct {
            fn at(c: Point, r: Point, co: f32, si: f32, x: f32, y: f32) Point {
                return .{ .x = c.x + co * r.x * x - si * r.y * y, .y = c.y + si * r.x * x + co * r.y * y };
            }
        };
        const c: Point = .{ .x = cx, .y = cy };
        const r: Point = .{ .x = rx, .y = ry };
        for (0..steps) |i| {
            const a = a0 + each * @as(f32, @floatFromInt(i));
            const e = a + each;
            const last = if (i + 1 == steps) q else At.at(c, r, cs, sn, @cos(e), @sin(e));
            try b.add(.cubic, &.{ At.at(c, r, cs, sn, @cos(a) - h * @sin(a), @sin(a) + h * @cos(a)), At.at(c, r, cs, sn, @cos(e) + h * @sin(e), @sin(e) - h * @cos(e)), last });
        }
    }

    // ── Gradients, clips, markers ───────────────────────────────────────────

    fn server(b: *Build, p: Paint, s: Shape) Error!Paint {
        if (p != .server) return p;
        const d = b.d;
        // What a gradient does not say comes from the one it names.
        var chain: [8]u32 = undefined;
        var n: usize = 0;
        var i: ?u32 = p.server;
        while (i) |x| {
            if (n == chain.len) break;
            const t = d.nodes[x].tag;
            if (t != .linearGradient and t != .radialGradient) break;
            chain[n] = x;
            n += 1;
            i = if (attr(d, x, "href")) |h| find(d, local(d, h)) else null;
        }
        if (n == 0) return .none;
        const Q = struct {
            d: *const Doc,
            chain: []const u32,
            fn get(q: @This(), name: []const u8) ?[]const u8 {
                for (q.chain) |x| if (attr(q.d, x, name)) |v| return v;
                return null;
            }
        };
        const q: Q = .{ .d = d, .chain = chain[0..n] };
        const radial = d.nodes[chain[0]].tag == .radialGradient;
        const boxed = if (q.get("gradientUnits")) |u| !std.mem.eql(u8, u, "userSpaceOnUse") else true;
        var v: Server = .{ .radial = radial, .boxed = boxed, .m = if (q.get("gradientTransform")) |t| transform(t) else .{}, .p = @splat(0), .spread = .pad, .first = @intCast(d.n_stops), .count = 0 };
        if (q.get("spreadMethod")) |x| v.spread = std.meta.stringToEnum(@TypeOf(v.spread), x) orelse .pad;
        const whole: [2]f32 = if (boxed) .{ 1, 1 } else .{ d.w, d.h };
        const names: [6][]const u8 = if (radial) .{ "cx", "cy", "r", "fx", "fy", "" } else .{ "x1", "y1", "x2", "y2", "", "" };
        const defaults: [6][]const u8 = if (radial) .{ "50%", "50%", "50%", "", "", "" } else .{ "0%", "0%", "100%", "0%", "", "" };
        for (names, defaults, 0..) |name, other, k| {
            if (name.len == 0) continue;
            const text = q.get(name) orelse other;
            v.p[k] = if (text.len == 0) v.p[k - 3] else length(text, whole[if (radial and k == 2) 0 else k % 2], 16) orelse 0;
        }
        if (radial and q.get("fy") == null) v.p[4] = v.p[1];
        for (chain[0..n]) |x| {
            var c = d.nodes[x].child;
            while (c != NONE) : (c = d.nodes[c].next) {
                if (d.nodes[c].tag != .stop) continue;
                if (d.n_stops == d.stops.len) return error.TooLarge;
                var rgb: color.Rgba = .{ .rgb = 0 };
                var a: f32 = 1;
                var st: Style = .{};
                _ = &st;
                const css = d.nodes[c].css;
                const look = struct {
                    fn in(text: []const u8, name: []const u8) ?[]const u8 {
                        var it = std.mem.tokenizeScalar(u8, text, ';');
                        while (it.next()) |y| {
                            const at = std.mem.findScalar(u8, y, ':') orelse continue;
                            if (std.mem.eql(u8, std.mem.trim(u8, y[0..at], " \t\r\n"), name)) return y[at + 1 ..];
                        }
                        return null;
                    }
                }.in;
                var by_class: [2]?[]const u8 = .{ null, null };
                for (d.rules[0..d.n_rules]) |r| if (r.kind == .class and std.mem.eql(u8, r.name, d.nodes[c].class)) {
                    by_class = .{ look(r.body, "stop-color") orelse by_class[0], look(r.body, "stop-opacity") orelse by_class[1] };
                };
                if (look(css, "stop-color") orelse by_class[0] orelse attr(d, c, "stop-color")) |t| rgb = color.parse(t) orelse rgb;
                if (look(css, "stop-opacity") orelse by_class[1] orelse attr(d, c, "stop-opacity")) |t| a = std.math.clamp(length(t, 1, 0) orelse 1, 0, 1);
                a *= rgb.a;
                const least = if (v.count == 0) 0 else d.stops[d.n_stops - 1].at;
                d.stops[d.n_stops] = .{ .at = std.math.clamp(length(attr(d, c, "offset") orelse "0", 1, 0) orelse 0, least, 1), .c = .{ @as(f32, @floatFromInt(rgb.rgb >> 16)) / 255 * a, @as(f32, @floatFromInt((rgb.rgb >> 8) & 0xFF)) / 255 * a, @as(f32, @floatFromInt(rgb.rgb & 0xFF)) / 255 * a, a } };
                d.n_stops += 1;
                v.count += 1;
            }
            if (v.count > 0) break;
        }
        if (v.count == 0) return .none;
        if (boxed) {
            const w = s.box[2] - s.box[0];
            const h = s.box[3] - s.box[1];
            if (w <= 0 or h <= 0) return .none;
            v.m = (Matrix{ .a = w, .d = h, .e = s.box[0], .f = s.box[1] }).mul(v.m);
        }
        v.m = (s.m.mul(v.m)).invert() orelse return .none;
        if (d.n_servers == d.servers.len) return error.TooLarge;
        d.servers[d.n_servers] = v;
        d.n_servers += 1;
        return .{ .server = @intCast(d.n_servers - 1) };
    }

    fn clipOf(b: *Build, name: []const u8, of: u32, m0: Matrix, outer: u32, view: View, depth: usize) Error!?u32 {
        const d = b.d;
        const i = find(d, name) orelse return outer;
        if (d.nodes[i].tag != .clipPath) return outer;
        if (d.n_clips == d.clips.len) return error.TooLarge;
        var m = m0;
        if (attr(d, i, "clipPathUnits")) |u| if (std.mem.eql(u8, u, "objectBoundingBox")) {
            const from_v = d.n_verbs;
            const from_p = d.n_points;
            const s = try b.outline(of, m, .{}, view) orelse return outer;
            d.n_verbs = from_v;
            d.n_points = from_p;
            m = m.mul(.{ .a = s.box[2] - s.box[0], .d = s.box[3] - s.box[1], .e = s.box[0], .f = s.box[1] });
        };
        if (attr(d, i, "transform")) |t| m = m.mul(transform(t));
        const first = d.n_clip_shapes;
        var c = d.nodes[i].child;
        while (c != NONE) : (c = d.nodes[c].next) {
            d.visits += 1;
            if (d.visits > 40000 or depth > 40) return error.TooLarge;
            var at = c;
            var mm = m;
            if (d.nodes[c].tag == .use) {
                at = find(d, local(d, attr(d, c, "href") orelse "")) orelse continue;
                mm = mm.mul(.{ .e = length(attr(d, c, "x") orelse "0", view.w, 16) orelse 0, .f = length(attr(d, c, "y") orelse "0", view.h, 16) orelse 0 });
            }
            const st = b.styleOf(at, .{});
            if (attr(d, at, "transform")) |t| mm = mm.mul(transform(t));
            if (!mm.sane() or !st.shown) continue;
            var s = try b.outline(at, mm, st, view) orelse continue;
            s.even_odd = st.clip_even_odd;
            if (d.n_clip_shapes == d.clip_shapes.len) return error.TooLarge;
            d.clip_shapes[d.n_clip_shapes] = s;
            d.n_clip_shapes += 1;
        }
        d.clips[d.n_clips] = .{ .first = @intCast(first), .count = @intCast(d.n_clip_shapes - first), .outer = outer };
        d.n_clips += 1;
        return @intCast(d.n_clips - 1);
    }

    fn markers(b: *Build, s: Shape, m: Matrix, st: Style, view: View, clip: u32, depth: usize) Error!void {
        const d = b.d;
        if (st.markers[0].len == 0 and st.markers[1].len == 0 and st.markers[2].len == 0) return;
        // The corners of the path, with the ways into and out of each.
        var p = s.point;
        var prev: Point = undefined;
        var into: ?Point = null;
        var start: Point = undefined;
        for (d.verbs[s.verb..][0..s.n_verbs], 0..) |v, k| {
            var out: ?Point = null;
            const here: Point = switch (v) { .move, .line => d.points[p], .cubic => d.points[p + 2], .close => start };
            if (v == .move) start = here;
            const way: ?Point = switch (v) {
                .move => null,
                .line, .close => sub(here, prev),
                .cubic => blk: {
                    const w = sub(here, d.points[p + 1]);
                    break :blk if (w.x == 0 and w.y == 0) sub(here, prev) else w;
                },
            };
            p += switch (v) { .move, .line => 1, .cubic => 3, .close => 0 };
            if (k + 1 < s.n_verbs) out = switch (d.verbs[s.verb + k + 1]) {
                .line => sub(d.points[p], here),
                .cubic => blk: {
                    const w = sub(d.points[p], here);
                    break :blk if (w.x == 0 and w.y == 0) sub(d.points[p + 2], here) else w;
                },
                .close => sub(start, here),
                .move => null,
            };
            if (v != .move) into = way else into = null;
            const which: usize = if (k == 0) 0 else if (k + 1 == s.n_verbs) 2 else 1;
            prev = here;
            const i = find(d, st.markers[which]) orelse continue;
            if (d.nodes[i].tag != .marker) continue;
            var turn: f32 = 0;
            if (into) |a| {
                turn = std.math.atan2(a.y, a.x);
                if (out) |o| if (which == 1) {
                    const l1 = @max(1e-6, @sqrt(a.x * a.x + a.y * a.y));
                    const l2 = @max(1e-6, @sqrt(o.x * o.x + o.y * o.y));
                    turn = std.math.atan2(a.y / l1 + o.y / l2, a.x / l1 + o.x / l2);
                };
            } else if (out) |o| turn = std.math.atan2(o.y, o.x);
            const orient = attr(d, i, "orient") orelse "0";
            if (std.mem.eql(u8, orient, "auto-start-reverse")) {
                if (which == 0) turn += std.math.pi;
            } else if (!std.mem.eql(u8, orient, "auto")) turn = (length(orient, 1, 0) orelse 0) * std.math.pi / 180;
            const w = length(attr(d, i, "markerWidth") orelse "3", view.w, 16) orelse 3;
            const h = length(attr(d, i, "markerHeight") orelse "3", view.h, 16) orelse 3;
            if (w <= 0 or h <= 0) continue;
            const units = attr(d, i, "markerUnits") orelse "strokeWidth";
            const k2 = if (std.mem.eql(u8, units, "userSpaceOnUse")) 1 else st.width;
            var box: View = .{ .w = w, .h = h };
            const fit = fitted(d, i, &box) orelse continue;
            const ref = (Matrix{ .a = fit.a, .b = fit.b, .c = fit.c, .d = fit.d }).apply(length(attr(d, i, "refX") orelse "0", box.w, 16) orelse 0, length(attr(d, i, "refY") orelse "0", box.h, 16) orelse 0);
            const at = m.mul(.{ .e = here.x, .f = here.y }).mul(.{ .a = @cos(turn), .b = @sin(turn), .c = -@sin(turn), .d = @cos(turn) }).mul(.{ .a = k2, .d = k2 }).mul(.{ .a = fit.a, .b = fit.b, .c = fit.c, .d = fit.d, .e = -ref.x, .f = -ref.y });
            if (!at.sane()) continue;
            const inner = b.styleOf(i, .{});
            var c = d.nodes[i].child;
            while (c != NONE) : (c = d.nodes[c].next) try b.visit(c, at, inner, box, clip, depth + 1);
        }
    }

    // ── Text ────────────────────────────────────────────────────────────────

    const Run = struct { text: []const u8, st: Style, dx: f32, dy: f32, w: f32 };
    const Words = struct {
        b: *Build,
        m: Matrix,
        view: View,
        clip: u32,
        x: f32 = 0,
        y: f32 = 0,
        runs: [64]Run = undefined,
        n: usize = 0,
        space: bool = true,

        fn flush(w: *Words) Error!void {
            var wide: f32 = 0;
            for (w.runs[0..w.n]) |r| wide += r.dx + r.w;
            if (w.n > 0) w.x -= switch (w.runs[0].st.anchor) { .start => 0, .middle => wide / 2, .end => wide };
            for (w.runs[0..w.n]) |r| {
                w.x += r.dx;
                w.y += r.dy;
                const drop: f32 = switch (r.st.base) { .alphabetic => 0, .middle => 0.35, .top => 0.8 };
                try w.b.glyphRun(r, w.m.mul(.{ .e = w.x, .f = w.y + drop * r.st.size }), w.clip);
                w.x += r.w;
            }
            w.n = 0;
        }
        fn walk(w: *Words, i: u32, st: Style, depth: usize) Error!void {
            const d = w.b.d;
            if (depth > 12) return error.TooLarge;
            d.visits += 1;
            if (d.visits > 40000) return error.TooLarge;
            const ax = attr(d, i, "x");
            const ay = attr(d, i, "y");
            if (ax != null or ay != null) {
                try w.flush();
                if (ax) |s| w.x = length(firstOf(s), w.view.w, st.size) orelse w.x;
                if (ay) |s| w.y = length(firstOf(s), w.view.h, st.size) orelse w.y;
            }
            var dx = length(firstOf(attr(d, i, "dx") orelse "0"), w.view.w, st.size) orelse 0;
            var dy = length(firstOf(attr(d, i, "dy") orelse "0"), w.view.h, st.size) orelse 0;
            var c = d.nodes[i].child;
            while (c != NONE) : (c = d.nodes[c].next) {
                const n = d.nodes[c];
                if (n.tag == .tspan or n.tag == .a) {
                    const inner = w.b.styleOf(c, st);
                    if (inner.shown) try w.walk(c, inner, depth + 1);
                    continue;
                }
                if (n.tag != .chars) continue;
                // White space is one space, and none at the ends.
                const from = d.n_text;
                for (n.text) |ch| {
                    const blank = std.ascii.isWhitespace(ch);
                    if (blank and w.space) continue;
                    w.space = blank;
                    if (d.n_text == d.text.len) return error.TooLarge;
                    d.text[d.n_text] = if (blank) ' ' else ch;
                    d.n_text += 1;
                }
                var t: []const u8 = d.text[from..d.n_text];
                if (depth == 0 and n.next == NONE) t = std.mem.trimEnd(u8, t, " ");
                if (t.len == 0) continue;
                if (w.n == w.runs.len) try w.flush();
                w.runs[w.n] = .{ .text = t, .st = st, .dx = dx, .dy = dy, .w = w.b.glyphs.run(w.b.glyphs.ctx, t, st.size, st.look, null) };
                w.n += 1;
                dx = 0;
                dy = 0;
            }
            // A place given without text still counts for what follows.
            if (dx != 0 or dy != 0) {
                try w.flush();
                w.x += dx;
                w.y += dy;
            }
        }
    };
    fn words(b: *Build, i: u32, m: Matrix, st: Style, view: View, clip: u32) Error!void {
        var w: Words = .{ .b = b, .m = m, .view = view, .clip = clip };
        try w.walk(i, st, 0);
        try w.flush();
    }

    fn glyphRun(b: *Build, r: Run, m: Matrix, clip: u32) Error!void {
        const d = b.d;
        if (r.st.size <= 0 or !m.sane()) return;
        const from_v = d.n_verbs;
        const from_p = d.n_points;
        // Outlines come as single lines; at a size that suits the picture.
        const up = std.math.clamp(m.scale(), 0.05, 20);
        const Pen = struct {
            b: *Build,
            k: f32,
            last: Point = .{ .x = -1e9, .y = 0 },
            full: bool = false,
            fn line(ctx: *anyopaque, x0: f32, y0: f32, x1: f32, y1: f32) void {
                const p: *@This() = @ptrCast(@alignCast(ctx));
                if (p.full) return;
                const a: Point = .{ .x = x0 * p.k, .y = y0 * p.k };
                const e: Point = .{ .x = x1 * p.k, .y = y1 * p.k };
                if (a.x != p.last.x or a.y != p.last.y) p.b.add(.move, &.{a}) catch {
                    p.full = true;
                    return;
                };
                p.b.add(.line, &.{e}) catch {
                    p.full = true;
                };
                p.last = e;
            }
        };
        var pen: Pen = .{ .b = b, .k = 1 / up };
        _ = b.glyphs.run(b.glyphs.ctx, r.text, @min(2000, r.st.size * up), r.st.look, .{ .ctx = &pen, .line = Pen.line });
        if (r.st.size * up > 2000) return;
        if (pen.full) return error.TooLarge;
        if (d.n_verbs == from_v) return;
        var s: Shape = .{ .verb = @intCast(from_v), .n_verbs = @intCast(d.n_verbs - from_v), .point = @intCast(from_p), .m = m };
        s.box = boxOf(d.points[from_p..d.n_points]);
        var st = r.st;
        st.even_odd = false;
        try b.finish(s, st, clip);
    }
};

fn firstOf(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n,");
    return t[0 .. std.mem.findAny(u8, t, " ,\t\r\n") orelse t.len];
}
fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}
fn boxOf(p: []const Point) [4]f32 {
    var b = [4]f32{ 1e9, 1e9, -1e9, -1e9 };
    for (p) |q| b = .{ @min(b[0], q.x), @min(b[1], q.y), @max(b[2], q.x), @max(b[3], q.y) };
    return b;
}

/// From the inside of a view box to the room it is shown in; the room then
/// is the view box. Null: there is nothing to see.
fn fitted(d: *const Doc, i: u32, view: *Build.View) ?Matrix {
    var n: Numbers = .{ .s = attr(d, i, "viewBox") orelse return .{} };
    const x = n.next() orelse return .{};
    const y = n.next() orelse return .{};
    const w = n.next() orelse return .{};
    const h = n.next() orelse return .{};
    if (w <= 0 or h <= 0) return null;
    const how = attr(d, i, "preserveAspectRatio") orelse "xMidYMid";
    var sx = view.w / w;
    var sy = view.h / h;
    var dx: f32 = 0;
    var dy: f32 = 0;
    if (std.mem.find(u8, how, "none") == null) {
        const k = if (std.mem.find(u8, how, "slice") != null) @max(sx, sy) else @min(sx, sy);
        dx = (view.w - w * k) * @as(f32, if (std.mem.find(u8, how, "xMin") != null) 0 else if (std.mem.find(u8, how, "xMax") != null) 1 else 0.5);
        dy = (view.h - h * k) * @as(f32, if (std.mem.find(u8, how, "YMin") != null) 0 else if (std.mem.find(u8, how, "YMax") != null) 1 else 0.5);
        sx = k;
        sy = k;
    }
    view.* = .{ .w = w, .h = h };
    return .{ .a = sx, .d = sy, .e = dx - x * sx, .f = dy - y * sy };
}

fn build(d: *Doc, src: []const u8, glyphs: Glyphs, fault: *Fault) Error!void {
    if (src.len > max_source) return error.TooLarge;
    var t: Tags = .{ .r = .{ .src = src, .fault = fault }, .d = d };
    if (!std.unicode.utf8ValidateSlice(src)) return t.r.bad("the text is not valid");
    try t.tree();
    // The size: as it says, or as its view box is.
    var box: ?[2]f32 = null;
    if (attr(d, d.root, "viewBox")) |v| {
        var n: Numbers = .{ .s = v };
        _ = n.next();
        _ = n.next();
        if (n.next()) |w| if (n.next()) |h| if (w > 0 and h > 0) {
            box = .{ w, h };
        };
    }
    const w = attr(d, d.root, "width");
    const h = attr(d, d.root, "height");
    const lw: ?f32 = if (w) |s| (if (std.mem.endsWith(u8, s, "%")) null else length(s, 100, 16)) else null;
    const lh: ?f32 = if (h) |s| (if (std.mem.endsWith(u8, s, "%")) null else length(s, 100, 16)) else null;
    const b0 = box orelse [2]f32{ lw orelse 300, lh orelse 150 };
    d.w = lw orelse if (lh) |x| x * b0[0] / b0[1] else b0[0];
    d.h = lh orelse ((d.w * b0[1]) / b0[0]);
    if (!(d.w > 0 and d.h > 0) or d.w > 20000 or d.h > 20000 or d.w / d.h > 200 or d.h / d.w > 200) return t.r.badAt(0, "the size of the picture is not usable");
    var b: Build = .{ .d = d, .glyphs = glyphs };
    try b.visit(d.root, .{}, .{}, .{ .w = d.w, .h = d.h }, NONE, 0);
}

// ── Drawing ─────────────────────────────────────────────────────────────────

const Edge = struct { x0: f32, y0: f32, x1: f32, y1: f32, w: i8 };
const max_edges = 60_000;
const sub_rows = 4;

/// Draws a `Doc` into RGBA pixels (premultiplied), a step at a time.
pub const Draw = struct {
    doc: *const Doc,
    px: []u8,
    /// One byte for each pixel.
    mask: []u8,
    w: u32,
    h: u32,
    scale: Matrix,

    next: usize,
    part: enum { clip, fill, stroke, done },
    row: u32,
    rows: u32,
    busy: bool,
    mask_of: u32,
    /// Clips still to be drawn into the mask, the inner one last.
    chain: [16]u32,
    chain_n: usize,
    chain_at: usize,
    even_odd: bool,
    paint: Paint,
    alpha: f32,

    edges: [max_edges]Edge,
    n: usize,
    index: [max_edges]u32,
    active: [max_edges]u32,
    n_active: usize,
    taken: usize,
    cover: [max_side]f32,
    clip_row: [max_side]f32,
    cross: [4096]Cross,
    failed: bool,

    const Cross = struct { x: f32, w: i8 };
    pub const max_side = 2048;

    /// `px` holds w * h * 4 bytes, `mask` w * h.
    pub fn begin(k: *Draw, doc: *const Doc, px: []u8, mask: []u8, w: u32, h: u32) void {
        std.debug.assert(w <= max_side and h <= max_side and px.len == @as(usize, w) * h * 4 and mask.len == @as(usize, w) * h);
        k.doc = doc;
        k.px = px;
        k.mask = mask;
        k.w = w;
        k.h = h;
        k.scale = .{ .a = @as(f32, @floatFromInt(w)) / doc.w, .d = @as(f32, @floatFromInt(h)) / doc.h };
        k.next = 0;
        k.part = .clip;
        k.busy = false;
        k.mask_of = NONE;
        k.failed = false;
        k.row = 0;
        k.rows = 0;
        @memset(px, 0);
    }

    /// Does about `budget` units of work (a unit is near a nanosecond or
    /// two). True when the picture is finished; it may have `failed`.
    pub fn step(k: *Draw, budget: usize) bool {
        var left: usize = budget;
        while (true) {
            if (k.failed) return true;
            if (k.busy) {
                while (k.row < k.rows) {
                    if (left == 0) return false;
                    left -|= k.line();
                }
                k.busy = false;
                k.after();
                continue;
            }
            if (k.next == k.doc.n_shapes) return true;
            if (left == 0) return false;
            left -|= k.prepare();
        }
    }

    fn after(k: *Draw) void {
        switch (k.part) {
            .clip => k.chain_at += 1,
            .fill => k.part = .stroke,
            .stroke => k.part = .done,
            .done => {},
        }
    }

    /// Makes the edges of the next thing to draw.
    fn prepare(k: *Draw) usize {
        const s = &k.doc.shapes[k.next];
        if (k.part == .clip) {
            if (s.clip == k.mask_of) {
                k.part = .fill;
                return 1;
            }
            if (k.chain_at == NONE_AT or k.chain_n == 0 or k.chain[0] != s.clip) {
                // From the innermost out; each multiplies the mask.
                k.chain_n = 0;
                var c = s.clip;
                while (c != NONE) : (c = k.doc.clips[c].outer) {
                    if (k.chain_n == k.chain.len) {
                        k.failed = true;
                        return 1;
                    }
                    k.chain[k.chain_n] = c;
                    k.chain_n += 1;
                }
                k.chain_at = 0;
                if (k.chain_n == 0) {
                    k.mask_of = NONE;
                    return 1;
                }
                @memset(k.mask, 255);
            }
            if (k.chain_at == k.chain_n) {
                k.mask_of = s.clip;
                k.chain_n = 0;
                return 1;
            }
            const c = k.doc.clips[k.chain[k.chain_at]];
            k.n = 0;
            for (k.doc.clip_shapes[c.first..][0..c.count]) |*x| k.fillEdges(x);
            k.even_odd = c.count == 1 and k.doc.clip_shapes[c.first].even_odd;
            return k.open(true);
        }
        if (k.part == .done) {
            k.next += 1;
            k.part = .clip;
            k.chain_n = 0;
            return 1;
        }
        const fill = k.part == .fill;
        k.paint = if (fill) s.fill else s.stroke;
        k.alpha = if (fill) s.fill_a else s.stroke_a;
        if (k.paint == .none or k.alpha <= 0) {
            k.after();
            return 1;
        }
        k.n = 0;
        if (fill) k.fillEdges(s) else k.strokeEdges(s);
        k.even_odd = fill and s.even_odd;
        return k.open(false);
    }
    const NONE_AT = std.math.maxInt(usize);

    /// Sorts the edges and finds the rows. For a clip, all rows.
    fn open(k: *Draw, all: bool) usize {
        if (k.failed) return 1;
        var lo: f32 = 1e9;
        var hi: f32 = -1e9;
        for (k.edges[0..k.n], 0..) |e, i| {
            lo = @min(lo, e.y0);
            hi = @max(hi, e.y1);
            k.index[i] = @intCast(i);
        }
        const h: f32 = @floatFromInt(k.h);
        if (all) {
            lo = 0;
            hi = h;
        }
        k.row = @intFromFloat(std.math.clamp(@floor(lo), 0, h));
        k.rows = @intFromFloat(std.math.clamp(@ceil(hi), 0, h));
        std.mem.sort(u32, k.index[0..k.n], @as([]const Edge, k.edges[0..k.n]), struct {
            fn less(e: []const Edge, a: u32, b: u32) bool {
                return e[a].y0 < e[b].y0;
            }
        }.less);
        k.n_active = 0;
        k.taken = 0;
        k.busy = true;
        return 20 + k.n * 40;
    }

    fn line(k: *Draw) usize {
        const w: f32 = @floatFromInt(k.w);
        const cover = k.cover[0 .. k.w];
        @memset(cover, 0);
        var x_lo: f32 = w;
        var x_hi: f32 = 0;
        var work: usize = 60;
        for (0..sub_rows) |q| {
            const y = @as(f32, @floatFromInt(k.row)) + (@as(f32, @floatFromInt(q)) + 0.5) / sub_rows;
            while (k.taken < k.n and k.edges[k.index[k.taken]].y0 <= y) : (k.taken += 1) {
                k.active[k.n_active] = k.index[k.taken];
                k.n_active += 1;
            }
            var n: usize = 0;
            var i: usize = 0;
            while (i < k.n_active) {
                const e = k.edges[k.active[i]];
                if (e.y1 <= y) {
                    k.n_active -= 1;
                    k.active[i] = k.active[k.n_active];
                    continue;
                }
                i += 1;
                if (n == k.cross.len) {
                    k.failed = true;
                    return work;
                }
                k.cross[n] = .{ .x = e.x0 + (e.x1 - e.x0) * ((y - e.y0) / (e.y1 - e.y0)), .w = e.w };
                n += 1;
            }
            work += 10 + 6 * k.n_active + n * 12;
            std.mem.sort(Cross, k.cross[0..n], {}, struct {
                fn less(_: void, a: Cross, b: Cross) bool {
                    return a.x < b.x;
                }
            }.less);
            var wind: i32 = 0;
            for (k.cross[0..n], 0..) |c, j| {
                wind += c.w;
                const in = if (k.even_odd) @as(u32, @bitCast(wind)) & 1 == 1 else wind != 0;
                if (!in or j + 1 == n) continue;
                const a = std.math.clamp(c.x, 0, w);
                const b = std.math.clamp(k.cross[j + 1].x, 0, w);
                if (b <= a) continue;
                x_lo = @min(x_lo, a);
                x_hi = @max(x_hi, b);
                const ia: usize = @intFromFloat(a);
                const ib: usize = @intFromFloat(b);
                if (ia == ib) {
                    cover[ia] += (b - a) / sub_rows;
                    continue;
                }
                cover[ia] += (@as(f32, @floatFromInt(ia + 1)) - a) / sub_rows;
                for (cover[ia + 1 .. ib]) |*v| v.* += 1.0 / @as(f32, sub_rows);
                if (ib < k.w) cover[ib] += (b - @as(f32, @floatFromInt(ib))) / sub_rows;
                work += (ib - ia) / 4;
            }
        }
        defer k.row += 1;
        const mask = k.mask[@as(usize, k.row) * k.w ..][0..k.w];
        if (k.part == .clip) {
            for (mask, cover) |*m, c| m.* = @intFromFloat(@as(f32, @floatFromInt(m.*)) * @min(1, c) + 0.5);
            return work + k.w;
        }
        if (x_hi <= x_lo) return work;
        const from: usize = @intFromFloat(@floor(x_lo));
        const to: usize = @min(k.w, @as(usize, @intFromFloat(@ceil(x_hi))));
        const clipped = k.mask_of != NONE;
        const out = k.px[(@as(usize, k.row) * k.w) * 4 ..][0 .. k.w * 4];
        var solid: [4]f32 = undefined;
        const s = if (k.paint == .server) &k.doc.servers[k.paint.server] else null;
        if (k.paint == .solid) {
            const c = k.paint.solid;
            const a = c.a * k.alpha;
            solid = .{ @as(f32, @floatFromInt(c.rgb >> 16)) / 255 * a, @as(f32, @floatFromInt((c.rgb >> 8) & 0xFF)) / 255 * a, @as(f32, @floatFromInt(c.rgb & 0xFF)) / 255 * a, a };
        }
        const inv = (Matrix{ .a = 1 / k.scale.a, .d = 1 / k.scale.d });
        for (from..to) |x| {
            var c = @min(1, cover[x]);
            if (c <= 0.002) continue;
            if (clipped) c *= @as(f32, @floatFromInt(mask[x])) / 255;
            var v = solid;
            if (s) |g| {
                const u = inv.apply(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(k.row)) + 0.5);
                v = k.gradient(g, g.m.apply(u.x, u.y));
                for (&v) |*z| z.* *= k.alpha;
            }
            const p = out[x * 4 ..][0..4];
            const rest = 1 - v[3] * c;
            for (p, v) |*o, z| o.* = @intFromFloat(std.math.clamp(z * c * 255 + @as(f32, @floatFromInt(o.*)) * rest + 0.5, 0, 255));
        }
        return work + (to - from) * @as(usize, if (s != null) 30 else 8);
    }

    fn gradient(k: *const Draw, g: *const Server, p: Point) [4]f32 {
        var t: f32 = undefined;
        if (g.radial) {
            const r = @max(1e-6, g.p[2]);
            // Along the ray from the focus through p to the circle.
            var fx = g.p[3] - g.p[0];
            var fy = g.p[4] - g.p[1];
            const far = @sqrt(fx * fx + fy * fy);
            if (far > r * 0.99) {
                fx *= r * 0.99 / far;
                fy *= r * 0.99 / far;
            }
            const dx = p.x - g.p[0] - fx;
            const dy = p.y - g.p[1] - fy;
            const a = dx * dx + dy * dy;
            const b = fx * dx + fy * dy;
            const c = fx * fx + fy * fy - r * r;
            t = if (a < 1e-12) 0 else a / @max(1e-9, @sqrt(@max(0, b * b - a * c)) - b);
        } else {
            const dx = g.p[2] - g.p[0];
            const dy = g.p[3] - g.p[1];
            const l = dx * dx + dy * dy;
            t = if (l < 1e-12) 1 else ((p.x - g.p[0]) * dx + (p.y - g.p[1]) * dy) / l;
        }
        if (!std.math.isFinite(t)) t = 1;
        t = switch (g.spread) {
            .pad => std.math.clamp(t, 0, 1),
            .repeat => t - @floor(t),
            .reflect => blk: {
                const m = t - 2 * @floor(t / 2);
                break :blk if (m > 1) 2 - m else m;
            },
        };
        const stops = k.doc.stops[g.first..][0..g.count];
        if (t <= stops[0].at) return stops[0].c;
        for (stops[1..], 1..) |s, i| if (t <= s.at) {
            const a = stops[i - 1];
            const u = (t - a.at) / @max(1e-6, s.at - a.at);
            var out: [4]f32 = undefined;
            for (&out, a.c, s.c) |*o, x, y| o.* = x + (y - x) * u;
            return out;
        };
        return stops[stops.len - 1].c;
    }

    // ── Edges ───────────────────────────────────────────────────────────────

    fn edge(k: *Draw, a: Point, b: Point) void {
        if (!std.math.isFinite(a.x + a.y + b.x + b.y)) return;
        const lim = 1e5;
        const p: Point = .{ .x = std.math.clamp(a.x, -lim, lim), .y = std.math.clamp(a.y, -lim, lim) };
        const q: Point = .{ .x = std.math.clamp(b.x, -lim, lim), .y = std.math.clamp(b.y, -lim, lim) };
        if (p.y == q.y or @max(p.y, q.y) <= 0 or @min(p.y, q.y) >= @as(f32, @floatFromInt(k.h))) return;
        if (k.n == max_edges) {
            k.failed = true;
            return;
        }
        k.edges[k.n] = if (p.y < q.y) .{ .x0 = p.x, .y0 = p.y, .x1 = q.x, .y1 = q.y, .w = 1 } else .{ .x0 = q.x, .y0 = q.y, .x1 = p.x, .y1 = p.y, .w = -1 };
        k.n += 1;
    }

    /// Gives the lines of a shape in its own space, curves cut fine enough
    /// for the picture's size.
    fn flat(k: *Draw, s: *const Shape, to: anytype) void {
        const m = k.scale.mul(s.m);
        const fine = @max(m.scale(), 0.001);
        var p: usize = s.point;
        var cur: Point = .{ .x = 0, .y = 0 };
        var start = cur;
        for (k.doc.verbs[s.verb..][0..s.n_verbs]) |v| {
            if (k.failed) return;
            switch (v) {
                .move => {
                    cur = k.doc.points[p];
                    start = cur;
                    p += 1;
                    to.move(cur);
                },
                .line => {
                    cur = k.doc.points[p];
                    p += 1;
                    to.line(cur);
                },
                .cubic => {
                    const a = k.doc.points[p];
                    const b = k.doc.points[p + 1];
                    const c = k.doc.points[p + 2];
                    p += 3;
                    const bow = (@abs(cur.x - 2 * a.x + b.x) + @abs(cur.y - 2 * a.y + b.y) + @abs(a.x - 2 * b.x + c.x) + @abs(a.y - 2 * b.y + c.y)) * fine;
                    const n: usize = @intFromFloat(std.math.clamp(@ceil(@sqrt(bow) * 1.2), 1, 96));
                    for (1..n + 1) |i| {
                        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                        const u = 1 - t;
                        const x0 = u * u * u;
                        const x1 = 3 * u * u * t;
                        const x2 = 3 * u * t * t;
                        const x3 = t * t * t;
                        to.line(.{ .x = x0 * cur.x + x1 * a.x + x2 * b.x + x3 * c.x, .y = x0 * cur.y + x1 * a.y + x2 * b.y + x3 * c.y });
                    }
                    cur = c;
                },
                .close => {
                    to.close();
                    cur = start;
                },
            }
        }
        to.end();
    }

    fn fillEdges(k: *Draw, s: *const Shape) void {
        const To = struct {
            k: *Draw,
            m: Matrix,
            start: Point = .{ .x = 0, .y = 0 },
            cur: Point = .{ .x = 0, .y = 0 },
            fn move(t: *@This(), p: Point) void {
                t.close();
                t.cur = t.m.apply(p.x, p.y);
                t.start = t.cur;
            }
            fn line(t: *@This(), p: Point) void {
                const q = t.m.apply(p.x, p.y);
                t.k.edge(t.cur, q);
                t.cur = q;
            }
            fn close(t: *@This()) void {
                t.k.edge(t.cur, t.start);
                t.cur = t.start;
            }
            fn end(t: *@This()) void {
                t.close();
            }
        };
        var to: To = .{ .k = k, .m = k.scale.mul(s.m) };
        k.flat(s, &to);
    }

    /// A piece of a stroke; all pieces turn the same way, so that together
    /// they are one area.
    fn piece(k: *Draw, m: Matrix, p: []const Point) void {
        var q: [40]Point = undefined;
        var area: f32 = 0;
        for (p, 0..) |a, i| q[i] = m.apply(a.x, a.y);
        for (0..p.len) |i| {
            const a = q[i];
            const b = q[(i + 1) % p.len];
            area += a.x * b.y - b.x * a.y;
        }
        for (0..p.len) |i| {
            const a = q[i];
            const b = q[(i + 1) % p.len];
            if (area >= 0) k.edge(a, b) else k.edge(b, a);
        }
    }

    fn strokeEdges(k: *Draw, s: *const Shape) void {
        const To = struct {
            k: *Draw,
            s: *const Shape,
            m: Matrix,
            half: f32,
            around: usize,
            start: Point = .{ .x = 0, .y = 0 },
            cur: Point = .{ .x = 0, .y = 0 },
            /// The first and the last way of this part, for its ends.
            first: ?Point = null,
            last: ?Point = null,
            any: bool = false,
            // Dashes.
            i: usize = 0,
            left: f32 = 0,
            on: bool = true,
            began_on: bool = true,

            fn dash0(t: *@This()) void {
                if (t.s.dashes == 0) return;
                var sum: f32 = 0;
                for (t.s.dash[0..t.s.dashes]) |d| sum += d;
                var at = @mod(t.s.offset, sum);
                t.i = 0;
                while (at >= t.s.dash[t.i]) {
                    at -= t.s.dash[t.i];
                    t.i = (t.i + 1) % t.s.dashes;
                    if (at <= 0 and t.s.dash[t.i] > 0) break;
                }
                t.left = t.s.dash[t.i] - @max(0, at);
                t.on = t.i % 2 == 0;
                t.began_on = t.on;
            }
            fn move(t: *@This(), p: Point) void {
                t.end();
                t.cur = p;
                t.start = p;
                t.first = null;
                t.last = null;
                t.any = true;
                t.dash0();
            }
            fn line(t: *@This(), p: Point) void {
                const d = sub(p, t.cur);
                const l = @sqrt(d.x * d.x + d.y * d.y);
                if (!(l > 1e-6)) return;
                const u: Point = .{ .x = d.x / l, .y = d.y / l };
                if (t.s.dashes == 0) {
                    if (t.last) |w| t.join(t.cur, w, u) else t.first = u;
                    t.bar(t.cur, p, u);
                    t.last = u;
                    t.cur = p;
                    return;
                }
                if (t.last) |w| {
                    if (t.on) t.join(t.cur, w, u);
                } else {
                    t.first = u;
                    if (t.on) t.cap(t.cur, u, true);
                }
                var at: f32 = 0;
                var parts: usize = 0;
                while (at < l) : (parts += 1) {
                    if (t.k.failed) return;
                    // So many dashes in one line are as good as a line.
                    if (parts == 20_000) return t.bar(.{ .x = t.cur.x + u.x * at, .y = t.cur.y + u.y * at }, p, u);
                    const e = @min(l, at + t.left);
                    const a: Point = .{ .x = t.cur.x + u.x * at, .y = t.cur.y + u.y * at };
                    const b: Point = .{ .x = t.cur.x + u.x * e, .y = t.cur.y + u.y * e };
                    if (t.on) t.bar(a, b, u);
                    t.left -= e - at;
                    // (what is left can be too little to move a far point)
                    const moved = e > at;
                    if (!moved) t.left = 0;
                    at = e;
                    if (t.left <= 1e-5) {
                        if (t.on) t.cap(b, u, false);
                        var guard: usize = 0;
                        while (t.left <= 1e-5 and guard < 9) : (guard += 1) {
                            t.i = (t.i + 1) % t.s.dashes;
                            t.on = t.i % 2 == 0;
                            t.left += t.s.dash[t.i];
                        }
                        if (t.on) t.cap(b, u, true);
                        // Dashes finer than a tenth of a pixel are a line.
                        if (!moved and t.left <= 1e-5) return;
                    }
                }
                t.last = u;
                t.cur = p;
            }
            fn close(t: *@This()) void {
                t.line(t.start);
                if (t.last) |w| if (t.first) |f| if (t.on and t.began_on) t.join(t.start, w, f);
                t.first = null;
                t.last = null;
                t.any = false;
                t.cur = t.start;
            }
            fn end(t: *@This()) void {
                if (!t.any) return;
                t.any = false;
                if (t.last == null) {
                    // A point: seen only with round or square ends.
                    if (t.s.cap != .butt) {
                        t.cap(t.cur, .{ .x = 1, .y = 0 }, true);
                        t.cap(t.cur, .{ .x = 1, .y = 0 }, false);
                    }
                    return;
                }
                if (t.s.dashes == 0) t.cap(t.start, t.first.?, true);
                if (t.on) t.cap(t.cur, t.last.?, false);
            }
            fn bar(t: *@This(), a: Point, b: Point, u: Point) void {
                const x = -u.y * t.half;
                const y = u.x * t.half;
                t.k.piece(t.m, &.{ .{ .x = a.x + x, .y = a.y + y }, .{ .x = b.x + x, .y = b.y + y }, .{ .x = b.x - x, .y = b.y - y }, .{ .x = a.x - x, .y = a.y - y } });
            }
            fn round(t: *@This(), c: Point) void {
                var q: [40]Point = undefined;
                for (q[0..t.around], 0..) |*p, i| {
                    const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(t.around)) * 2 * std.math.pi;
                    p.* = .{ .x = c.x + t.half * @cos(a), .y = c.y + t.half * @sin(a) };
                }
                t.k.piece(t.m, q[0..t.around]);
            }
            fn cap(t: *@This(), p: Point, u: Point, begin_: bool) void {
                switch (t.s.cap) {
                    .butt => {},
                    .round => t.round(p),
                    .square => {
                        const q: Point = if (begin_) .{ .x = p.x - u.x * t.half, .y = p.y - u.y * t.half } else .{ .x = p.x + u.x * t.half, .y = p.y + u.y * t.half };
                        t.bar(p, q, u);
                    },
                }
            }
            fn join(t: *@This(), p: Point, a: Point, b: Point) void {
                const turn = a.x * b.y - a.y * b.x;
                const dot = a.x * b.x + a.y * b.y;
                if (@abs(turn) < 1e-4 and dot > 0) return;
                if (t.s.join == .round) return t.round(p);
                const side: f32 = if (turn > 0) -1 else 1;
                const q0: Point = .{ .x = p.x - a.y * t.half * side, .y = p.y + a.x * t.half * side };
                const q1: Point = .{ .x = p.x - b.y * t.half * side, .y = p.y + b.x * t.half * side };
                if (t.s.join == .miter) {
                    // The length of the tip over the width: 1 / sin(half the angle).
                    const c = @sqrt(@max(0, (1 + dot) / 2));
                    if (c > 1e-4 and 1 / c <= t.s.miter) {
                        const mx = q0.x + q1.x - 2 * p.x;
                        const my = q0.y + q1.y - 2 * p.y;
                        const l = @max(1e-6, @sqrt(mx * mx + my * my));
                        const r = t.half / c;
                        return t.k.piece(t.m, &.{ p, q0, .{ .x = p.x + mx / l * r, .y = p.y + my / l * r }, q1 });
                    }
                }
                t.k.piece(t.m, &.{ p, q0, q1 });
            }
        };
        const m = k.scale.mul(s.m);
        const fine = m.scale();
        // Thinner than a pixel is drawn a pixel wide, and lighter.
        var half = s.width / 2;
        if (half * fine < 0.5 and fine > 0) {
            k.alpha *= @max(0.25, half * fine * 2);
            half = 0.5 / fine;
        }
        var to: To = .{ .k = k, .s = s, .m = m, .half = half, .around = @intFromFloat(std.math.clamp(@ceil(@sqrt(half * fine) * 5), 8, 40)) };
        // Dashes too fine to see make a whole line.
        var plain = s.*;
        if (s.dashes > 0) {
            var sum: f32 = 0;
            for (s.dash[0..s.dashes]) |d| sum += d;
            if (sum * fine < 0.5) {
                plain.dashes = 0;
                to.s = &plain;
            }
        }
        k.flat(s, &to);
    }
};

/// The work one picture may cost; more than that fails.
pub const max_work = 6_000_000_000;

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const T = struct {
    var doc: Doc = undefined;
    var draw: Draw = undefined;
    var px: [128 * 128 * 4]u8 = undefined;
    var mask: [128 * 128]u8 = undefined;
    var fault: Fault = .{};

    /// Boxes for letters: enough to see where text stands.
    fn boxes(_: *anyopaque, text: []const u8, size: f32, _: Glyphs.Look, out: ?Glyphs.Pen) f32 {
        const w = size * 0.5;
        if (out) |p| for (text, 0..) |c, i| if (c != ' ') {
            const x = @as(f32, @floatFromInt(i)) * w;
            p.line(p.ctx, x, 0, x + w * 0.8, 0);
            p.line(p.ctx, x + w * 0.8, 0, x + w * 0.8, -size * 0.7);
            p.line(p.ctx, x + w * 0.8, -size * 0.7, x, -size * 0.7);
            p.line(p.ctx, x, -size * 0.7, x, 0);
        };
        return @as(f32, @floatFromInt(text.len)) * w;
    }
    var nothing: u8 = 0;
    const glyphs: Glyphs = .{ .ctx = &nothing, .run = boxes };

    fn show(src: []const u8) !void {
        read(&doc, src, glyphs, &fault) catch |e| {
            std.debug.print("line {d}: {s}\n", .{ fault.line, fault.what });
            return e;
        };
        draw.begin(&doc, &px, &mask, 128, 128);
        while (!draw.step(5000)) {}
        try testing.expect(!draw.failed);
    }
    fn at(x: usize, y: usize) [4]u8 {
        return px[(y * 128 + x) * 4 ..][0..4].*;
    }
    fn like(x: usize, y: usize, want: [4]u8) !void {
        const got = at(x, y);
        for (got, want) |a, b| if (@abs(@as(i32, a) - b) > 3) {
            std.debug.print("at {d},{d}: {any}, not {any}\n", .{ x, y, got, want });
            return error.WrongColour;
        };
    }
};
const top = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 128 128'>";

test "shapes and their colours" {
    try T.show(top ++ "<rect x='10' y='10' width='40' height='40' fill='red'/><circle cx='90' cy='30' r='20' fill='#00ff00'/><path d='M10 70h40v40h-40z M20 80v20h20v-20z' fill='blue' fill-rule='evenodd'/></svg>");
    try T.like(30, 30, .{ 255, 0, 0, 255 });
    try T.like(5, 5, .{ 0, 0, 0, 0 });
    try T.like(90, 30, .{ 0, 255, 0, 255 });
    try T.like(72, 12, .{ 0, 0, 0, 0 });
    try T.like(15, 75, .{ 0, 0, 255, 255 });
    try T.like(30, 90, .{ 0, 0, 0, 0 });
}
test "strokes, joins and dashes" {
    try T.show(top ++ "<path d='M20 20H100V100' fill='none' stroke='black' stroke-width='10'/><line x1='10' y1='120' x2='110' y2='120' stroke='red' stroke-width='6' stroke-dasharray='10 10'/></svg>");
    try T.like(60, 20, .{ 0, 0, 0, 255 });
    try T.like(103, 17, .{ 0, 0, 0, 255 });
    try T.like(60, 60, .{ 0, 0, 0, 0 });
    try T.like(15, 120, .{ 255, 0, 0, 255 });
    try T.like(25, 120, .{ 0, 0, 0, 0 });
    try T.like(35, 120, .{ 255, 0, 0, 255 });
}
test "groups, use, clips, gradients and sheets" {
    try T.show(top ++
        "<style>.a{fill:lime} #b{opacity:.5}</style><defs><rect id='r' width='20' height='20'/><clipPath id='c'><circle cx='64' cy='64' r='20'/></clipPath><linearGradient id='g'><stop offset='0' stop-color='black'/><stop offset='100%' stop-color='white'/></linearGradient></defs>" ++
        "<g transform='translate(10 10)'><use href='#r' class='a'/></g><use id='b' href='#r' x='100' fill='red'/><rect y='44' width='128' height='40' fill='blue' clip-path='url(#c)'/><rect y='100' width='128' height='20' fill='url(#g)'/></svg>");
    try T.like(20, 20, .{ 0, 255, 0, 255 });
    try T.like(110, 10, .{ 128, 0, 0, 128 });
    try T.like(64, 64, .{ 0, 0, 255, 255 });
    try T.like(10, 64, .{ 0, 0, 0, 0 });
    try T.like(64, 110, .{ 128, 128, 128, 255 });
}
test "arcs, markers and text" {
    try T.show(top ++ "<defs><marker id='m' markerWidth='10' markerHeight='10' refX='0' refY='5' orient='auto' markerUnits='userSpaceOnUse'><path d='M0 0L10 5L0 10z' fill='red'/></marker></defs><line x1='10' y1='20' x2='60' y2='20' stroke='black' marker-end='url(#m)'/><path d='M20 90a20 20 0 0 1 40 0z'/><text x='100' y='60' text-anchor='middle' font-size='20'>ab</text></svg>");
    try T.like(63, 20, .{ 255, 0, 0, 255 });
    try T.like(40, 80, .{ 0, 0, 0, 255 });
    try T.like(40, 95, .{ 0, 0, 0, 0 });
    try T.like(94, 55, .{ 0, 0, 0, 255 });
}
test "nothing from outside, and what is wrong is said" {
    try T.show(top ++ "<script>alert(1)</script><image href='https://a.b/c.png' width='10' height='10'/><rect onclick='x()' width='5' height='5'/></svg>");
    try testing.expect(T.doc.left_out.scripts and T.doc.left_out.pictures);
    for ([_][]const u8{
        "",                                                                      "hello",                                    "<svg", "<svg>", "<svg><g></svg>", "<html></html>", top ++ "<rect width=5/></svg>",
        "<!DOCTYPE svg [<!ENTITY a \"b\">]><svg/>",                             "<svg viewBox='0 0 1 100000'/>",            top ++ "<!-- ",
    }) |bad| try testing.expectError(error.Bad, read(&T.doc, bad, T.glyphs, &T.fault));
    // A picture that names itself ends.
    try testing.expectError(error.TooLarge, read(&T.doc, top ++ "<g id='a'><use href='#a'/><use href='#a'/></g></svg>", T.glyphs, &T.fault));
}
test "damaged pictures neither crash nor hang" {
    const whole = top ++ "<style>.a{fill:lime}</style><defs><marker id='m' orient='auto'><path d='M0 0L10 5L0 10z'/></marker><radialGradient id='g' fx='.2'><stop offset='0' stop-color='red'/><stop offset='1'/></radialGradient><clipPath id='c'><rect width='9' height='1e3'/></clipPath></defs>" ++
        "<g transform='rotate(30 10 10) scale(2,.5) skewX(4)' clip-path='url(#c)'><path class='a' d='M1 2c3 4 5 6 7 8s9 9 1 1q2 3 4 5t6 7A5 6 7 0 1 9 9L-1e4 3z' stroke='url(#g)' stroke-width='3' stroke-dasharray='1 2 3' marker-mid='url(#m)'/></g><text x='3' dy='1em'>a<tspan dx='2'>b &amp; c</tspan></text></svg>";
    try T.show(whole);
    for (0..whole.len) |n| {
        read(&T.doc, whole[0..n], T.glyphs, &T.fault) catch continue;
    }
    var rng = std.Random.DefaultPrng.init(11);
    const r = rng.random();
    var buf: [whole.len]u8 = undefined;
    var drawn: usize = 0;
    for (0..3000) |_| {
        @memcpy(&buf, whole);
        for (0..1 + r.uintLessThan(usize, 6)) |_| {
            const at = r.uintLessThan(usize, buf.len);
            switch (r.uintLessThan(u8, 4)) {
                0 => buf[at] = r.intRangeAtMost(u8, 32, 126),
                1 => buf[at] = "0123456789.-e"[r.uintLessThan(usize, 13)],
                2 => buf[at] = whole[r.uintLessThan(usize, whole.len)],
                else => {
                    const n = @min(12, buf.len - at);
                    const from = r.uintLessThan(usize, whole.len - n);
                    std.mem.copyForwards(u8, buf[at..][0..n], whole[from..][0..n]);
                },
            }
        }
        read(&T.doc, &buf, T.glyphs, &T.fault) catch continue;
        T.draw.begin(&T.doc, &T.px, &T.mask, 128, 128);
        var steps: usize = 0;
        while (!T.draw.step(200_000)) : (steps += 1) try testing.expect(steps < 20_000);
        drawn += 1;
    }
    try testing.expect(drawn > 100);
}
