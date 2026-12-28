//! The boxes a page consists of, made anew from the styled tree whenever a
//! style or the tree changed.
const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const css = @import("css.sig");
const st = @import("style.sig");
const forms = @import("forms.sig");
const text = @import("text.sig");
const Node = dom.Node;
const Style = st.Style;
const Arena = js.heap.Arena;
const Chars = js.value.Chars;
pub const Oom = error{OutOfMemory};

pub const Kind = enum(u8) { block, flex, grid, table, row_group, row, cell, caption, replaced, field, inline_, text, br };
pub const Out = enum(u8) { flow, float, absolute };
pub const Margin = struct {
    pos: f32 = 0,
    neg: f32 = 0,
    pub fn of(x: f32) Margin {
        return .{ .pos = @max(0, x), .neg = @min(0, x) };
    }
    pub fn with(a: Margin, b: Margin) Margin {
        return .{ .pos = @max(a.pos, b.pos), .neg = @min(a.neg, b.neg) };
    }
    pub fn sum(a: Margin) f32 {
        return a.pos + a.neg;
    }
};
/// What a box is laid out in.
pub const Space = struct {
    /// Width and height of the containing block; the height when it is known.
    w: f32,
    h: ?f32 = null,
    /// The size the parent demands of the border box.
    fix_w: ?f32 = null,
    fix_h: ?f32 = null,
    /// As narrow as the content allows, up to w.
    shrink: bool = false,
};
pub const Rect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

pub const Box = struct {
    kind: Kind,
    out: Out = .flow,
    anon: bool = false,
    /// Its children stand in lines.
    lined: bool = false,
    /// Content stands in the middle of its height (buttons, fields).
    centered: bool = false,
    node: ?*Node = null,
    style: *const Style,
    parent: ?*Box = null,
    first: ?*Box = null,
    last: ?*Box = null,
    next: ?*Box = null,
    /// The box whose upper left corner x and y count from; it scrolls and
    /// clips this one.
    up: ?*Box = null,

    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    /// top, right, bottom, left
    m: [4]f32 = @splat(0),
    p: [4]f32 = @splat(0),
    b: [4]f32 = @splat(0),
    /// Where it would stand if it were in the flow.
    static: [2]f32 = .{ 0, 0 },
    static_up: ?*Box = null,
    /// Baselines of the first and last line, from the top.
    base: ?f32 = null,
    base_last: ?f32 = null,
    /// Margins that reach out of it.
    top: Margin = .{},
    bottom: Margin = .{},
    through: bool = false,
    /// Size of what can be scrolled to, from the padding edge.
    sw: f32 = 0,
    sh: f32 = 0,
    para: ?*@import("lines.sig").Para = null,
    /// Text that comes from no node.
    str: []const u8 = "",
    /// Which part of its node's text it shows.
    part: [2]u32 = .{ 0, std.math.maxInt(u32) },
    marker: ?*Box = null,
    legend: ?*Box = null,
    /// Of a table: where its grid is, below a caption.
    grid_y: f32 = 0,
    grid_h: f32 = 0,
    span: [2]u32 = .{ 1, 1 },
    /// Natural size of a picture and the like.
    nat_w: f32 = 0,
    nat_h: f32 = 0,
    ratio: f32 = 0,
    /// Inline box: how far its baseline lies above that of the line.
    raise: f32 = 0,
    /// Smallest and largest width of the content.
    sizes: ?[2]f32 = null,
    laid: ?Space = null,
    measured: [2]?struct { in: Space, h: f32, w: f32, base: ?f32 } = .{ null, null },
    /// Height of the content when it is known before the content is; its
    /// limits.
    known: ?f32 = null,
    lo_h: f32 = 0,
    hi_h: f32 = std.math.inf(f32),
    // For painting: place in the page, and what cuts it off.
    ax: f32 = 0,
    ay: f32 = 0,
    clip: ?*const anyopaque = null,

    pub fn append(b: *Box, c: *Box) void {
        c.parent = b;
        if (b.last) |l| l.next = c else b.first = c;
        b.last = c;
    }
    pub fn edges(b: *const Box, axis: u1) f32 {
        return if (axis == 0) b.p[1] + b.p[3] + b.b[1] + b.b[3] else b.p[0] + b.p[2] + b.b[0] + b.b[2];
    }
    pub fn left(b: *const Box) f32 {
        return b.p[3] + b.b[3];
    }
    pub fn head(b: *const Box) f32 {
        return b.p[0] + b.b[0];
    }
    pub fn innerW(b: *const Box) f32 {
        return @max(0, b.w - b.edges(0));
    }
    pub fn innerH(b: *const Box) f32 {
        return @max(0, b.h - b.edges(1));
    }
    /// Nothing of the outside reaches in, and nothing of it reaches out.
    pub fn closed(b: *const Box) bool {
        if (b.kind != .block) return true;
        if (b.out != .flow or b.parent == null) return true;
        const s = b.style;
        return (s.clips() and s.overflow_x != .clip) or switch (s.display) {
            .block, .list_item => false,
            // (an inline box around blocks)
            .inline_ => false,
            else => true,
        } or s.contain or b.centered or s.columns > 0 or s.column_w.kind == .px or b.parent.?.kind != .block or (b.node != null and b.node.?.isEl(.fieldset));
    }
    pub fn scrolls(b: *const Box, axis: u1) bool {
        const o = if (axis == 0) b.style.overflow_x else b.style.overflow_y;
        if (o == .scroll or o == .auto or o == .hidden) {
            const have = if (axis == 0) b.w - b.b[1] - b.b[3] else b.h - b.b[0] - b.b[2];
            return (if (axis == 0) b.sw else b.sh) > have + 0.5;
        }
        return false;
    }
};
pub fn of(n: *const Node) ?*Box {
    return @ptrCast(@alignCast(n.box orelse return null));
}

pub const Natural = struct { w: f32, h: f32, ratio: f32 = 0 };
pub const Builder = struct {
    a: *Arena,
    doc: *dom.Doc,
    /// The natural size of a picture, canvas or drawing.
    natural: *const fn (ctx: ?*anyopaque, n: *Node) ?Natural,
    ctx: ?*anyopaque = null,
    counters: [64]struct { name: []const u8, v: i32, depth: u32 } = undefined,
    n_counters: usize = 0,
    depth: u32 = 0,
    quotes: u32 = 0,

    fn new(u: *Builder, b: Box) Oom!*Box {
        const x = &(try u.a.alloc(Box, 1))[0];
        x.* = b;
        return x;
    }
    fn styleOf(n: *const Node) ?*const Style {
        return @ptrCast(@alignCast(n.style orelse return null));
    }

    pub fn page(u: *Builder, root: *const Style) Oom!*Box {
        const b = try u.new(.{ .kind = .block, .style = root });
        var c = u.doc.node.first;
        while (c) |n| : (c = n.next) try u.node(b, n);
        return b;
    }
    fn node(u: *Builder, p: *Box, n: *Node) Oom!void {
        n.box = null;
        if (u.depth > 400) return;
        if (n.kind == .text) {
            if (n.data.?.len == 0) return;
            const b = try u.new(.{ .kind = .text, .style = p.style, .node = n });
            n.box = b;
            return p.append(b);
        }
        if (n.kind != .element) return;
        const s = styleOf(n) orelse return;
        if (s.display == .none) {
            var c = n.every(n);
            while (c) |x| : (c = x.every(n)) x.box = null;
            return;
        }
        u.count(s);
        u.depth += 1;
        defer {
            u.depth -= 1;
            while (u.n_counters > 0 and u.counters[u.n_counters - 1].depth > u.depth + 1) u.n_counters -= 1;
        }
        if (n.isEl(.br)) return p.append(try u.new(.{ .kind = .br, .style = s, .node = n }));
        if (n.isEl(.wbr)) return p.append(try u.new(.{ .kind = .text, .style = s, .str = "\u{200B}" }));
        if (s.display == .contents) return u.children(p, n, s);
        const b = try u.new(.{ .kind = kindOf(s.display), .style = s, .node = n });
        n.box = b;
        b.out = if (s.position == .absolute or s.position == .fixed) .absolute else if (s.float != .none) .float else .flow;
        if (n.ns == .svg and n.tag == .svg) {
            b.kind = .replaced;
        } else if (n.ns == .html) switch (n.tag) {
            .img, .canvas, .video, .iframe, .embed, .object, .audio => b.kind = .replaced,
            .input => {
                if (forms.typeOf(n) == .image) b.kind = .replaced else {
                    b.kind = .field;
                    try u.field(b, n, s);
                }
            },
            .textarea => {
                b.kind = .field;
                try u.field(b, n, s);
            },
            .select => if (!(n.has("multiple") or (n.attrNum("size") orelse 0) > 1)) {
                b.kind = .field;
                try u.field(b, n, s);
            },
            .progress, .meter => b.kind = .field,
            .button => b.centered = true,
            .td, .th => b.span = .{ num(n, "colspan"), num(n, "rowspan") },
            else => {},
        };
        p.append(b);
        if (b.kind == .replaced) {
            if (n.isEl(.img) and n.extra == null) {
                // Its words stand for a picture that is not there.
                if (n.attr("alt")) |alt| if (alt.len > 0) {
                    b.str = try u.utf8(alt.chars());
                };
            }
            if (u.natural(u.ctx, n)) |x| {
                b.nat_w = x.w;
                b.nat_h = x.h;
                b.ratio = if (x.ratio > 0) x.ratio else if (x.h > 0) x.w / x.h else 0;
            }
            return;
        }
        if (b.kind == .field) return;
        if (s.display == .list_item) try u.mark(b, n, s);
        if (s.before) |q| try u.pseudo(b, q);
        try u.children(b, n, s);
        if (s.after) |q| try u.pseudo(b, q);
        if (s.first_letter) |q| if (b.kind != .inline_) try u.initial(b, q);
        if (n.isEl(.ruby) and b.kind == .inline_) try u.readings(b);
        try u.settle(b);
    }
    fn num(n: *const Node, name: []const u8) u32 {
        return @intFromFloat(std.math.clamp(n.attrNum(name) orelse 1, 1, 1000));
    }
    fn children(u: *Builder, b: *Box, n: *Node, s: *const Style) Oom!void {
        _ = s;
        var c = n.firstSeen();
        while (c) |x| : (c = x.nextSeen()) try u.node(b, x);
    }
    fn kindOf(d: st.Display) Kind {
        return switch (d) {
            .flex, .inline_flex => .flex,
            .grid, .inline_grid => .grid,
            .table, .inline_table => .table,
            .row_group, .header_group, .footer_group => .row_group,
            .row => .row,
            .cell => .cell,
            .caption => .caption,
            .inline_ => .inline_,
            else => .block,
        };
    }
    /// Stands in a line together with text.
    pub fn inLine(b: *const Box) bool {
        if (b.kind == .text or b.kind == .br or b.kind == .inline_) return true;
        return switch (b.style.display) {
            .inline_, .inline_block, .inline_flex, .inline_grid, .inline_table => true,
            else => false,
        };
    }
    fn blank(b: *const Box) bool {
        if (b.kind != .text or b.style.keepsSpaces()) return false;
        if (b.str.len > 0) return false;
        const c = (b.node orelse return true).data.?.chars();
        for (0..c.len()) |i| if (!dom.isBlank(c.at(i))) return false;
        return true;
    }
    /// Signs and what is written above them (<rt>): each pair a small column
    /// that stands in the line on its signs.
    fn readings(u: *Builder, b: *Box) Oom!void {
        var k = b.first;
        b.first = null;
        b.last = null;
        var signs: ?*Box = null;
        while (k) |x| {
            k = x.next;
            x.next = null;
            if (x.node == null or !x.node.?.isEl(.rt)) {
                if (signs == null and blank(x)) {
                    b.append(x);
                    continue;
                }
                if (signs == null) signs = try u.nameless(b, .block);
                signs.?.append(x);
                continue;
            }
            const c = try u.nameless(b, .inline_block);
            c.append(x);
            if (signs) |q| {
                try u.settle(q);
                c.append(q);
            }
            signs = null;
            try u.settle(c);
            b.append(c);
        }
        // Nothing stands above the last ones.
        if (signs) |q| {
            k = q.first;
            while (k) |x| {
                k = x.next;
                x.next = null;
                b.append(x);
            }
        }
    }
    fn nameless(u: *Builder, b: *Box, display: st.Display) Oom!*Box {
        const s = &(try u.a.alloc(Style, 1))[0];
        s.* = b.style.child();
        s.display = display;
        s.@"align" = .center;
        return u.new(.{ .kind = .block, .style = s, .anon = true });
    }
    /// The children are there: groups them as the kind of box needs it.
    fn settle(u: *Builder, b: *Box) Oom!void {
        var blocks = false;
        var lines = false;
        var c = b.first;
        while (c) |x| : (c = x.next) {
            if (x.out != .flow) continue;
            if (inLine(x)) {
                if (!blank(x)) lines = true;
            } else blocks = true;
        }
        switch (b.kind) {
            .inline_ => if (blocks) {
                // Blocks inside an inline box: it becomes a block itself.
                b.kind = .block;
            } else return,
            .block, .cell, .caption => {},
            .flex, .grid => {
                if (b.first == null) return;
                return u.group(b, true);
            },
            .table, .row_group => return u.wrapParts(b, .row),
            .row => return u.wrapParts(b, .cell),
            else => return,
        }
        if (!blocks) {
            b.lined = lines;
            if (!lines) {
                // Only what floats or hangs, and blanks between
                var k = b.first;
                b.first = null;
                b.last = null;
                while (k) |x| {
                    k = x.next;
                    x.next = null;
                    if (x.out != .flow) b.append(x);
                }
            }
            return;
        }
        if (lines) return u.group(b, false);
        try u.group(b, false);
    }
    /// What cannot stand in a table, a group or a row by itself goes into a
    /// row or a cell without a name.
    fn wrapParts(u: *Builder, b: *Box, how: Kind) Oom!void {
        var k = b.first;
        b.first = null;
        b.last = null;
        var run: ?*Box = null;
        while (k) |x| {
            k = x.next;
            x.next = null;
            const fits = x.out == .absolute or if (how == .cell) x.kind == .cell else switch (x.kind) {
                .row, .row_group, .caption => true,
                else => x.style.display == .column or x.style.display == .column_group,
            };
            if (fits) {
                if (x.out != .absolute) run = null;
                b.append(x);
                continue;
            }
            if (run == null) {
                if (blank(x)) continue;
                const s = &(try u.a.alloc(Style, 1))[0];
                s.* = b.style.child();
                s.display = if (how == .row) .row else .cell;
                run = try u.new(.{ .kind = how, .style = s, .anon = true });
                b.append(run.?);
            }
            run.?.append(x);
        }
        k = b.first;
        while (k) |x| : (k = x.next) if (x.anon and x.kind == how) try u.settle(x);
    }
    /// Runs of inline boxes go into blocks without a name.
    fn group(u: *Builder, b: *Box, items: bool) Oom!void {
        var k = b.first;
        b.first = null;
        b.last = null;
        var run: ?*Box = null;
        var any = false;
        while (k) |x| {
            k = x.next;
            x.next = null;
            const in = if (items) x.kind == .text or x.kind == .br else (inLine(x) and x.out == .flow) or (x.out != .flow and run != null and any);
            if (in) {
                const r = run orelse blk: {
                    const s = &(try u.a.alloc(Style, 1))[0];
                    s.* = b.style.child();
                    s.display = .block;
                    any = false;
                    run = try u.new(.{ .kind = .block, .style = s, .anon = true, .lined = true });
                    break :blk run.?;
                };
                if (!any and !blank(x)) {
                    any = true;
                    b.append(r);
                }
                r.append(x);
                continue;
            }
            if (x.out != .flow and run != null and !any) {
                b.append(x);
                continue;
            }
            run = null;
            any = false;
            b.append(x);
        }
    }

    // ── What comes from no node ─────────────────────────────────────────────

    pub fn utf8(u: *Builder, c: Chars) Oom![]const u8 {
        return js.strings.toUtf8(c, try u.a.alloc(u8, c.len() * 3));
    }
    fn count(u: *Builder, s: *const Style) void {
        inline for (.{ "counter_reset", "counter_set", "counter_inc" }, .{ 0, 0, 1 }, 0..) |f, usual, how| {
            const v = @field(s, f);
            if (v.len > 0 and !css.is(v, "none")) {
                var it = std.mem.tokenizeAny(u8, v, " \t\n");
                var name = it.next();
                while (name) |w| {
                    name = it.next();
                    var x: i32 = usual;
                    if (name) |q| if (std.fmt.parseInt(i32, q, 10) catch null) |y| {
                        x = y;
                        name = it.next();
                    };
                    const c = u.counter(w);
                    if (how == 0 or c == null) {
                        if (u.n_counters < u.counters.len) {
                            u.counters[u.n_counters] = .{ .name = w, .v = x, .depth = u.depth + 1 };
                            u.n_counters += 1;
                        }
                    } else u.counters[c.?].v = if (how == 1) x else u.counters[c.?].v + x;
                }
            }
        }
    }
    fn counter(u: *Builder, name: []const u8) ?usize {
        var i = u.n_counters;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, u.counters[i].name, name)) return i;
        }
        return null;
    }
    /// Takes the first letter, with the marks around it, out of its text.
    fn initial(u: *Builder, b: *Box, s: *const Style) Oom!void {
        var up = b;
        var last: ?*Box = null;
        var c = b.first;
        while (c) |x| {
            if (x.out == .flow and x.kind == .text and x.node != null and x.str.len == 0) {
                const t = x.node.?.data.?.chars();
                var i: usize = 0;
                while (i < t.len() and t.at(i) <= ' ') i += 1;
                if (i < t.len()) {
                    var seen = false;
                    while (i < t.len()) {
                        const q = t.point(i);
                        const sign = (q.cp < 128 and std.ascii.isPunctuation(@intCast(q.cp))) or (q.cp >= 0x2010 and q.cp <= 0x203E) or q.cp == 0xAB or q.cp == 0xBB;
                        if (seen and !sign) break;
                        seen = seen or !sign;
                        i += q.n;
                    }
                    const f = try u.new(.{ .kind = .inline_, .style = s, .str = "::", .out = if (s.float != .none) .float else .flow });
                    if (f.out == .float) f.kind = .block;
                    f.append(try u.new(.{ .kind = .text, .style = s, .node = x.node, .part = .{ 0, @intCast(i) } }));
                    x.part[0] = @intCast(i);
                    f.parent = up;
                    f.next = x;
                    if (last) |l| l.next = f else up.first = f;
                    return u.settle(f);
                }
            } else if (x.out == .flow and x.kind != .inline_ and x.kind != .block) return;
            if (x.out == .flow and x.first != null) {
                up = x;
                last = null;
                c = x.first;
                continue;
            }
            last = x;
            c = x.next;
            while (c == null and up != b) {
                last = up;
                c = up.next;
                up = up.parent.?;
            }
        }
    }
    fn pseudo(u: *Builder, p: *Box, s: *const Style) Oom!void {
        u.count(s);
        const b = try u.new(.{ .kind = kindOf(s.display), .style = s });
        b.out = if (s.position == .absolute or s.position == .fixed) .absolute else if (s.float != .none) .float else .flow;
        b.str = "::";
        const t = try u.content(p.node, s);
        if (t.len > 0) b.append(try u.new(.{ .kind = .text, .style = s, .str = t }));
        p.append(b);
        try u.settle(b);
    }
    /// The words of `content`.
    fn content(u: *Builder, n: ?*Node, s: *const Style) Oom![]const u8 {
        const v = s.content orelse return "";
        var out: [2048]u8 = undefined;
        var k: usize = 0;
        var i: usize = 0;
        while (i < v.len) {
            const c = v[i];
            var piece: []const u8 = "";
            var b: [512]u8 = undefined;
            if (c == '"' or c == '\'') {
                const e = css.stringEnd(v, i);
                piece = unescape(v[i + 1 .. @max(i + 1, @min(e, v.len) -| 1)], &b);
                i = e;
            } else if (css.isSpace(c) or c == '/') {
                if (c == '/') break; // what follows is for being read out
                i += 1;
                continue;
            } else {
                var e = i;
                while (e < v.len and !css.isSpace(v[e]) and v[e] != '(') e += 1;
                const w = v[i..e];
                var arg: []const u8 = "";
                if (e < v.len and v[e] == '(') {
                    const z = css.closing(v, e);
                    arg = css.trim(v[e + 1 .. z]);
                    e = @min(v.len, z + 1);
                }
                i = e;
                if (css.is(w, "attr")) {
                    if (n) |x| piece = x.attrText(arg, &b) orelse "";
                } else if (css.is(w, "counter") or css.is(w, "counters")) {
                    var it = std.mem.splitScalar(u8, arg, ',');
                    const name = css.trim(it.next() orelse "");
                    const sep = if (css.is(w, "counters")) css.unquote(css.trim(it.next() orelse "")) else "";
                    const how = st.listType(css.trim(it.next() orelse "decimal"));
                    if (sep.len > 0) {
                        var m: usize = 0;
                        for (u.counters[0..u.n_counters]) |q| if (std.mem.eql(u8, q.name, name)) {
                            if (m > 0 and m + sep.len < b.len) {
                                @memcpy(b[m..][0..sep.len], sep);
                                m += sep.len;
                            }
                            if (m + 40 < b.len) m += ordinal(how.kind, q.v, b[m..]).len;
                        };
                        piece = b[0..m];
                    } else piece = ordinal(how.kind, if (u.counter(name)) |q| u.counters[q].v else 0, &b);
                } else if (css.is(w, "open-quote")) {
                    piece = if (u.quotes % 2 == 0) "\u{201C}" else "\u{2018}";
                    u.quotes += 1;
                } else if (css.is(w, "close-quote")) {
                    u.quotes -|= 1;
                    piece = if (u.quotes % 2 == 0) "\u{201D}" else "\u{2019}";
                }
            }
            const m = @min(piece.len, out.len - k);
            @memcpy(out[k..][0..m], piece[0..m]);
            k += m;
        }
        return u.a.dupe(out[0..k]);
    }
    pub fn unescape(s: []const u8, b: []u8) []const u8 {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len and n + 4 < b.len) {
            if (s[i] != '\\') {
                b[n] = s[i];
                n += 1;
                i += 1;
                continue;
            }
            i += 1;
            var x: u32 = 0;
            const from = i;
            while (i < s.len and i < from + 6) : (i += 1) x = x * 16 + (std.fmt.charToDigit(s[i], 16) catch break);
            if (i == from) {
                if (i < s.len and s[i] != '\n') {
                    b[n] = s[i];
                    n += 1;
                }
                i += 1;
                continue;
            }
            if (i < s.len and css.isSpace(s[i])) i += 1;
            n += js.strings.encode(if (x == 0 or x > 0x10FFFF) 0xFFFD else x, b[n..]);
        }
        return b[0..n];
    }
    /// The number or sign before an item of a list.
    fn mark(u: *Builder, b: *Box, n: *Node, s: *const Style) Oom!void {
        const k = s.list.kind;
        if (k == .none and s.marker == null) return;
        var buf: [64]u8 = undefined;
        var t: []const u8 = switch (k) {
            .none => "",
            .disc => "\u{2022} ",
            .circle => "\u{25E6} ",
            .square => "\u{25AA} ",
            .closed => "\u{25B8} ",
            .opened => "\u{25BE} ",
            .string => s.list.s,
            else => blk: {
                const m = ordinal(k, place(n), &buf);
                buf[m.len] = '.';
                buf[m.len + 1] = ' ';
                break :blk buf[0 .. m.len + 2];
            },
        };
        const ms = &(try u.a.alloc(Style, 1))[0];
        ms.* = if (s.marker) |x| x.* else s.child();
        ms.display = .block;
        ms.white = .pre;
        ms.@"align" = .start;
        ms.indent = .{};
        ms.transform_text = .none;
        ms.deco = .{};
        if (ms.content != null) {
            t = try u.content(n, ms);
        }
        if (t.len == 0) return;
        const word = try u.new(.{ .kind = .text, .style = ms, .str = try u.a.dupe(t) });
        if (s.list_inside) {
            ms.display = .inline_;
            return b.append(word);
        }
        const m = try u.new(.{ .kind = .block, .style = ms, .lined = true, .anon = true, .parent = b, .up = b });
        m.append(word);
        b.marker = m;
    }
    fn place(n: *const Node) i32 {
        if (n.attrNum("value")) |v| return @intFromFloat(std.math.clamp(v, -1e9, 1e9));
        var k: i32 = 0;
        var x: ?*const Node = n;
        while (x) |y| : (x = y.prevEl()) if (y.isEl(.li)) {
            if (y != n) if (y.attrNum("value")) |v| return k + @as(i32, @intFromFloat(std.math.clamp(v, -1e9, 1e9)));
            k += 1;
        };
        const l = n.parent orelse return k;
        if (l.isEl(.ol)) {
            if (l.has("reversed")) {
                var all: i32 = 0;
                var c = l.firstEl();
                while (c) |y| : (c = y.nextEl()) all += @intFromBool(y.isEl(.li));
                return all - k + 1;
            }
            if (l.attrNum("start")) |v| return k - 1 + @as(i32, @intFromFloat(std.math.clamp(v, -1e9, 1e9)));
        }
        return k;
    }
    pub fn ordinal(k: st.ListKind, v: i32, b: []u8) []const u8 {
        switch (k) {
            .lower_alpha, .upper_alpha, .lower_greek => if (v > 0) {
                const base: u32 = if (k == .lower_greek) 24 else 26;
                var x: u32 = @intCast(v);
                var d: [8]u32 = undefined;
                var n: usize = 0;
                while (x > 0 and n < d.len) {
                    x -= 1;
                    d[n] = x % base;
                    x /= base;
                    n += 1;
                }
                var o: usize = 0;
                while (n > 0) {
                    n -= 1;
                    o += js.strings.encode(switch (k) {
                        .lower_alpha => 'a' + d[n],
                        .upper_alpha => 'A' + d[n],
                        else => 0x3B1 + d[n] + @intFromBool(d[n] >= 17),
                    }, b[o..]);
                }
                return b[0..o];
            },
            .lower_roman, .upper_roman => if (v > 0 and v < 4000) {
                var x = v;
                var o: usize = 0;
                const r = [_]struct { i32, []const u8 }{ .{ 1000, "m" }, .{ 900, "cm" }, .{ 500, "d" }, .{ 400, "cd" }, .{ 100, "c" }, .{ 90, "xc" }, .{ 50, "l" }, .{ 40, "xl" }, .{ 10, "x" }, .{ 9, "ix" }, .{ 5, "v" }, .{ 4, "iv" }, .{ 1, "i" } };
                for (r) |q| while (x >= q[0]) : (x -= q[0]) for (q[1]) |c| {
                    b[o] = if (k == .upper_roman) std.ascii.toUpper(c) else c;
                    o += 1;
                };
                return b[0..o];
            },
            .hebrew => if (v > 0 and v < 1000) {
                var x: u32 = @intCast(v);
                var o: usize = 0;
                while (x >= 100) {
                    const h: u32 = @min(4, x / 100);
                    o += js.strings.encode(0x5E7 + h - 1, b[o..]);
                    x -= h * 100;
                }
                if (x == 15 or x == 16) {
                    o += js.strings.encode(0x5D8, b[o..]);
                    x -= 9;
                } else if (x >= 10) {
                    o += js.strings.encode(([_]u32{ 0x5D9, 0x5DB, 0x5DC, 0x5DE, 0x5E0, 0x5E1, 0x5E2, 0x5E4, 0x5E6 })[x / 10 - 1], b[o..]);
                    x %= 10;
                }
                if (x > 0) o += js.strings.encode(0x5D0 + x - 1, b[o..]);
                return b[0..o];
            },
            .decimal_zero => if (v >= 0 and v < 10) return std.fmt.bufPrint(b, "0{d}", .{v}) catch "",
            else => {},
        }
        return std.fmt.bufPrint(b, "{d}", .{v}) catch "";
    }

    // ── Fields ──────────────────────────────────────────────────────────────

    /// The text a field shows lies in a block of its own inside.
    fn field(u: *Builder, b: *Box, n: *Node, s: *const Style) Oom!void {
        const t: forms.Type = if (n.isEl(.input)) forms.typeOf(n) else .text;
        var words: []const u8 = "";
        var hint = false;
        if (n.isEl(.select)) {
            b.centered = true;
            if (forms.chosen(n)) |o| {
                if (o.attr("label")) |l| {
                    words = try u.utf8(l.chars());
                } else if (o.first) |f| if (f.data) |d| {
                    words = try u.collapse(try u.utf8(d.chars()));
                };
            }
        } else {
            b.centered = !n.isEl(.textarea);
            switch (t) {
                .checkbox, .radio, .range, .color, .hidden, .image => return,
                .submit => words = if (n.data) |d| try u.utf8(d.chars()) else "Submit",
                .reset => words = if (n.data) |d| try u.utf8(d.chars()) else "Reset",
                .button => words = if (n.data) |d| try u.utf8(d.chars()) else "",
                .file => words = if (n.data) |d| try u.utf8(d.chars()) else "No file chosen",
                else => if (forms.held(n)) |c| {
                    words = try u.utf8(c);
                    if (t == .password) {
                        const m = std.unicode.utf8CountCodepoints(words) catch words.len;
                        const dots = try u.a.alloc(u8, m * 3);
                        for (0..m) |i| @memcpy(dots[i * 3 ..][0..3], "\u{2022}");
                        words = dots;
                    }
                },
            }
            if (words.len == 0) if (n.attr("placeholder")) |q| {
                words = try u.utf8(q.chars());
                hint = true;
            };
            if (words.len == 0) switch (t) {
                .date => words = "dd/mm/yyyy",
                .time => words = "--:--",
                .month => words = "--------- ----",
                .week => words = "Week --, ----",
                .@"datetime-local" => words = "dd/mm/yyyy --:--",
                else => {},
            };
        }
        const is_ = &(try u.a.alloc(Style, 1))[0];
        is_.* = if (hint and s.placeholder != null) s.placeholder.?.* else s.child();
        is_.display = .block;
        if (!n.isEl(.textarea)) is_.white = .pre;
        if (hint and s.placeholder == null) is_.color = .{ 0.46, 0.46, 0.46, 1 };
        const inner = try u.new(.{ .kind = .block, .style = is_, .anon = true, .lined = true, .node = null });
        inner.append(try u.new(.{ .kind = .text, .style = is_, .str = words, .node = null, .anon = hint }));
        b.append(inner);
    }
    fn collapse(u: *Builder, s: []const u8) Oom![]const u8 {
        const o = try u.a.alloc(u8, s.len);
        var n: usize = 0;
        for (std.mem.trim(u8, s, " \t\n\r")) |c| {
            const x: u8 = if (css.isSpace(c)) ' ' else c;
            if (x == ' ' and n > 0 and o[n - 1] == ' ') continue;
            o[n] = x;
            n += 1;
        }
        return o[0..n];
    }
};
