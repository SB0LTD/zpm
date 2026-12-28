//! From rules to the style of every element, and the animations and
//! transitions between styles.
const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const css = @import("css.sig");
const st = @import("style.sig");
const props = @import("props.sig");
const Prop = props.Prop;
const Node = dom.Node;
const Style = st.Style;
const Arena = js.heap.Arena;
const Error = js.Error || error{OutOfMemory};

const Match = struct { rank: u64, decls: u32, n: u32 };
const max_matches = 512;
/// Elements inside each other; what lies deeper is not shown.
const max_depth = 500;

const Running = struct {
    node: *Node,
    /// A transition of this property, or else keyframes by name.
    prop: Prop = .custom,
    name: []const u8 = "",
    how: st.Animation = .{},
    start: f64 = 0,
    from: *const Style = undefined,
    to: *const Style = undefined,
    frames: []css.Frame = &.{},
    styles: []Style = &.{},
    seen: bool = true,
    /// Rounds told of so far; -1: not begun.
    round: f32 = -1,
    done: bool = false,
};
pub const EventKind = enum { transition_end, transition_start, animation_start, animation_end, animation_round };
pub const Event = struct { node: *Node, kind: EventKind, name: []const u8, time: f32 };

pub const Cascade = struct {
    doc: *dom.Doc,
    sheets: css.Css = undefined,
    arenas: [2]Arena = .{ .{}, .{} },
    which: u1 = 0,
    /// Values of the frame of the moment.
    tick_mem: Arena = .{},
    state: css.State = .{},
    /// The shadow root that the element of the moment stands in.
    tree: ?*Node = null,
    media: css.Media = .{},
    now: f64 = 0,
    rem: f32 = 16,
    running: [1024]Running = undefined,
    n_running: usize = 0,
    events: [256]Event = undefined,
    n_events: usize = 0,
    /// The width of "0" in a style, for the unit ch.
    digit: ?*const fn (ctx: ?*anyopaque, s: *const Style) f32 = null,
    ctx: ?*anyopaque = null,
    root: ?*Style = null,
    /// Rank of each layer.
    matches: [max_matches]Match = undefined,
    n_matches: usize = 0,
    too_deep: bool = false,
    /// More rules for more elements than there is time for.
    too_much: bool = false,

    pub fn init(c: *Cascade, d: *dom.Doc) error{OutOfMemory}!void {
        c.* = .{ .doc = d };
        try c.sheets.init(d.vm);
        for (&c.arenas) |*a| a.region = try js.heap.Region.reserve(1 << 30);
        c.tick_mem.region = try js.heap.Region.reserve(256 << 20);
    }
    pub fn mem(c: *Cascade) *Arena {
        return &c.arenas[c.which];
    }
    pub fn trace(c: *Cascade) void {
        const vm = c.doc.vm;
        c.sheets.trace();
        for (c.running[0..c.n_running]) |r| vm.heap.mark(@ptrCast(r.node));
        for (c.events[0..c.n_events]) |e| vm.heap.mark(@ptrCast(e.node));
        vm.markPtr(c.state.hover);
        vm.markPtr(c.state.active);
        vm.markPtr(c.state.focus);
        vm.markPtr(c.state.target);
    }

    /// Every element gets its style anew.
    pub fn restyle(c: *Cascade) Error!void {
        // (a page that was too much once gets less from then on)
        css.begin(if (c.too_much) 20_000_000 else 100_000_000);
        defer if (css.spent()) {
            c.too_much = true;
        };
        c.which ^= 1;
        const a = c.mem();
        a.reset();
        c.sheets.check(c.media);
        for (c.running[0..c.n_running]) |*r| r.seen = false;
        const base = &(try a.alloc(Style, 1))[0];
        base.* = .{ .display = .block, .size = 16 * c.media.letters };
        // Values of @property before anyone sets them
        const reg = c.sheets.registered.slice();
        if (reg.len > 0) {
            const l = try a.alloc(st.Var, reg.len);
            var n: usize = 0;
            for (reg) |r| if (r.initial) |v| {
                l[n] = .{ .name = r.name, .value = v };
                n += 1;
            };
            const v = &(try a.alloc(st.Vars, 1))[0];
            v.* = .{ .up = null, .names = l[0..n] };
            base.vars = v;
        }
        c.root = null;
        c.rem = 16 * c.media.letters;
        var n = c.doc.node.first;
        c.too_deep = false;
        c.tree = null;
        while (n) |x| : (n = x.next) if (x.kind == .element) try c.walk(x, base, 0);
        // Those whose element or rule is gone
        var k: usize = 0;
        for (c.running[0..c.n_running]) |r| if (r.seen) {
            c.running[k] = r;
            k += 1;
        };
        c.n_running = k;
        try c.tick();
    }
    fn walk(c: *Cascade, n: *Node, parent: *const Style, depth: u32) Error!void {
        const old: ?*Style = if (n.style) |p| @ptrCast(@alignCast(p)) else null;
        const s = try c.compute(n, parent);
        if (c.root == null) {
            c.root = s;
            c.rem = s.size;
        }
        n.style = s;
        try c.follow(n, if (old) |o| o.base orelse o else null, s);
        var k = n.firstSeen();
        if (depth == max_depth and k != null) {
            s.display = .none;
            c.too_deep = true;
        }
        if (s.display == .none) {
            var x = n.every(n);
            while (x) |y| : (x = y.every(n)) y.style = null;
            return;
        }
        // Those that no slot shows, and what a slot shows when it has none
        if (n.shade != null or (n.isEl(.slot) and k != n.first)) {
            var x = n.first;
            while (x) |y| : (x = y.next) if (n.shade == null or y.slotOf() == null) forget(y);
        }
        const tree = c.tree;
        defer c.tree = tree;
        if (n.shade) |x| c.tree = x else if (k) |x| if (x.parent != n) {
            const r = x.root();
            c.tree = if (r.is.shadow) r else null;
        };
        while (k) |x| : (k = x.nextSeen()) if (x.kind == .element) try c.walk(x, s, depth + 1);
    }
    fn forget(n: *Node) void {
        var x: ?*Node = n;
        while (x) |y| : (x = y.every(n)) {
            y.style = null;
            y.box = null;
        }
    }
    pub fn of(n: *const Node) ?*Style {
        return @ptrCast(@alignCast(n.style orelse return null));
    }

    // ── One element ─────────────────────────────────────────────────────────

    const Look = struct { c: *Cascade, n: *Node, el: css.PseudoEl, others: std.enums.EnumSet(css.PseudoEl) = .empty, above: css.Names };
    fn take(l: *Look, s: *const css.Selector) Error!void {
        const c = l.c;
        if (s.el != l.el and (l.el != .none or l.others.contains(s.el))) return;
        if (!css.Css.mayFit(s, &l.above)) return;
        const r = c.sheets.rules.items[s.rule - 1];
        if (r.origin != .ua and css.spent()) return;
        if (!c.sheets.holds(r.cond)) return;
        if (r.origin != .ua and r.tree != c.tree and !s.far) return;
        c.state.tree = r.tree;
        if (!c.sheets.matches(s.*, l.n, &c.state)) return;
        if (s.el != l.el) {
            l.others.insert(s.el);
            return;
        }
        if (c.n_matches == max_matches) return;
        css.did(r.n_decls);
        const layer: u64 = if (r.layer == css.NONE) 0xFFF else @min(r.layer, 0xFFE);
        c.matches[c.n_matches] = .{ .rank = (@as(u64, @intFromEnum(r.origin)) << 62) | (@as(u64, @intFromBool(r.tree == c.tree or r.tree == null)) << 60) | (layer << 48) | (@as(u64, @min(s.spec, 0xFFFFFF)) << 24) | (r.order & 0xFFFFFF), .decls = r.decls, .n = r.n_decls };
        c.n_matches += 1;
    }
    fn gather(c: *Cascade, n: *Node, el: css.PseudoEl) Error!std.enums.EnumSet(css.PseudoEl) {
        c.n_matches = 0;
        var l = Look{ .c = c, .n = n, .el = el, .above = css.Css.namesAbove(n) };
        try c.sheets.candidates(n, &l, take);
        c.state.tree = null;
        std.mem.sort(Match, c.matches[0..c.n_matches], {}, struct {
            fn less(_: void, x: Match, y: Match) bool {
                return x.rank < y.rank;
            }
        }.less);
        return l.others;
    }

    pub fn compute(c: *Cascade, n: *Node, parent: *const Style) Error!*Style {
        const a = c.mem();
        const others = try c.gather(n, .none);
        const s = &(try a.alloc(Style, 1))[0];
        s.* = parent.child();
        var buf: [8192]u8 = undefined;
        var inline_css: []const u8 = "";
        if (n.attr("style")) |v| {
            const ch = v.chars();
            inline_css = if (ch.len() * 3 < buf.len) js.strings.toUtf8(ch, &buf) else js.strings.toUtf8(ch, try a.alloc(u8, ch.len() * 3));
            // Values are kept as slices of it.
            inline_css = try c.sheets.tidyIn(a, inline_css);
        }
        try c.build(s, n, parent, inline_css);
        fixUp(s, parent, n);
        var it = others.iterator();
        while (it.next()) |el| {
            const slot: *?*Style = switch (el) {
                .before => &s.before,
                .after => &s.after,
                .marker => &s.marker,
                .first_letter => &s.first_letter,
                .placeholder => &s.placeholder,
                .selection => &s.selection,
                .backdrop => &s.backdrop_el,
                .scrollbar => &s.scrollbar,
                .thumb => &s.thumb,
                .track => &s.track,
                .range_thumb => &s.range_thumb,
                .range_track => &s.range_track,
                .file_button => &s.file_button,
                else => continue,
            };
            _ = try c.gather(n, el);
            const q = &(try a.alloc(Style, 1))[0];
            q.* = s.child();
            try c.build(q, null, s, "");
            if (el == .before or el == .after) {
                if (q.content == null or q.display == .none) continue;
                fixUp(q, s, null);
            }
            if (el == .first_letter) fixUp(q, s, null);
            slot.* = q;
        }
        return s;
    }

    /// Applies what was gathered.
    fn build(c: *Cascade, s: *Style, n: ?*Node, parent: *const Style, own: []const u8) Error!void {
        const a = c.mem();
        const list = c.matches[0..c.n_matches];
        var cx = st.Ctx{ .a = a, .em = s.size, .rem = c.rem, .vw = c.media.w, .vh = c.media.h, .parent = parent, .current = s.color, .dark = c.media.dark, .letters = c.media.letters };
        // 1. Custom properties
        var vars: [256]st.Var = undefined;
        var n_vars: usize = 0;
        for ([_]bool{ false, true }) |imp| {
            for (list) |m| for (c.sheets.decls.items[m.decls..][0..m.n]) |d| {
                if (d.prop == .custom and d.important == imp) setVar(&vars, &n_vars, d.name, d.value);
            };
            var it = css.Decls{ .s = own };
            while (it.next()) |r| if (r.important == imp and std.mem.startsWith(u8, r.name, "--")) setVar(&vars, &n_vars, r.name, r.value);
        }
        if (n_vars > 0) {
            const l = try a.alloc(st.Var, n_vars);
            @memcpy(l, vars[0..n_vars]);
            const v = &(try a.alloc(st.Vars, 1))[0];
            v.* = .{ .up = parent.vars, .names = l };
            for (l) |*x| {
                const t = x.value orelse continue;
                if (css.is(t, "inherit") or css.is(t, "unset")) {
                    x.value = lookup(parent.vars, x.name);
                } else if (css.is(t, "initial")) x.value = null;
            }
            for (l) |*x| if (x.value) |t| {
                if (std.mem.indexOf(u8, t, "var(") != null) x.value = try c.fill(v, t, 0, x.name);
            };
            s.vars = v;
        }
        // 2. What the units of the others hang on, 3. the others
        if (n) |x| hints(s, x, &cx);
        for (0..2) |pass| {
            if (pass == 1) {
                cx.em = s.size;
                cx.current = s.color;
                cx.lh = s.lineOf() orelse (s.size * 1.2);
                cx.ch = s.size * 0.5;
                if (c.digit) |f| cx.ch = f(c.ctx, s);
                cx.dark = if (s.scheme == .normal) c.media.dark and false else s.scheme == .dark;
            }
            for ([_]bool{ false, true }) |imp| {
                for (list) |m| for (c.sheets.decls.items[m.decls..][0..m.n]) |d| {
                    if (d.important == imp) try c.one(s, d, pass, &cx);
                };
                var it = css.Decls{ .s = own };
                while (it.next()) |r| if (r.important == imp) if (css.toDecl(r)) |d| try c.one(s, d, pass, &cx);
            }
        }
    }
    fn one(c: *Cascade, s: *Style, d: css.Decl, pass: usize, cx: *st.Ctx) Error!void {
        const early = switch (d.prop) {
            .font, .@"font-size", .@"font-family", .@"font-weight", .@"font-style", .@"font-variant", .color, .@"color-scheme", .direction => true,
            .custom => return,
            else => false,
        };
        if (early != (pass == 0)) {
            if (d.prop != .all) return;
        }
        var v = d.value;
        if (std.mem.indexOf(u8, v, "var(") != null) v = try c.fill(s.vars, v, 0, "") orelse "unset";
        if (std.mem.indexOf(u8, v, "env(") != null) v = "0px";
        _ = try st.apply(s, d.prop, v, cx);
        if (d.prop == .color) cx.current = s.color;
    }
    fn setVar(l: *[256]st.Var, n: *usize, name: []const u8, v: []const u8) void {
        for (l[0..n.*]) |*x| if (std.mem.eql(u8, x.name, name)) {
            x.value = v;
            return;
        };
        if (n.* == l.len) return;
        l[n.*] = .{ .name = name, .value = v };
        n.* += 1;
    }
    pub fn lookup(v0: ?*const st.Vars, name: []const u8) ?[]const u8 {
        var v = v0;
        while (v) |x| : (v = x.up) for (x.names) |q| if (std.mem.eql(u8, q.name, name)) return q.value;
        return null;
    }
    /// The text with every var() put in; null when one is missing.
    fn fill(c: *Cascade, vars: ?*const st.Vars, t: []const u8, depth: u32, self: []const u8) Error!?[]const u8 {
        if (depth > 20) return null;
        const a = c.mem();
        var parts: [64][]const u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, t, i, "var(")) |at| {
            if (at > 0 and (std.ascii.isAlphanumeric(t[at - 1]) or t[at - 1] == '-')) {
                if (n == parts.len) return null;
                parts[n] = t[i .. at + 4];
                n += 1;
                i = at + 4;
                continue;
            }
            if (n + 2 > parts.len) return null;
            parts[n] = t[i..at];
            n += 1;
            const e = css.closing(t, at + 3);
            const in = t[at + 4 .. e];
            const k = css.findAny(in, 0, ",");
            const name = css.trim(in[0..k]);
            var v = if (std.mem.eql(u8, name, self)) null else lookup(vars, name);
            if (v) |x| if (std.mem.indexOf(u8, x, "var(") != null) {
                v = try c.fill(vars, x, depth + 1, name);
            };
            if (v == null) {
                if (k >= in.len) return null;
                v = css.trim(in[k + 1 ..]);
                if (std.mem.indexOf(u8, v.?, "var(") != null) v = try c.fill(vars, v.?, depth + 1, self) orelse return null;
            }
            parts[n] = v.?;
            n += 1;
            i = @min(t.len, e + 1);
        }
        if (n == parts.len) return null;
        parts[n] = t[i..];
        n += 1;
        var len: usize = 0;
        for (parts[0..n]) |p| len += p.len;
        if (len > 1 << 20) return null;
        const out = try a.alloc(u8, len);
        len = 0;
        for (parts[0..n]) |p| {
            @memcpy(out[len..][0..p.len], p);
            len += p.len;
        }
        return css.trim(out);
    }

    /// Attributes that speak of looks.
    fn hints(s: *Style, n: *Node, cx: *st.Ctx) void {
        if (n.ns == .svg) return svgHints(s, n, cx);
        var b: [256]u8 = undefined;
        if (n.attrText("dir", &b)) |v| {
            if (css.is(v, "rtl")) s.rtl = true else if (css.is(v, "ltr")) s.rtl = false else if (css.is(v, "auto")) s.unicode_bidi = .plaintext;
        }
        switch (n.tag) {
            .img, .canvas, .video, .iframe, .embed, .object, .table, .td, .th, .hr, .col, .input => {
                if (n.tag == .input and !n.attrIs("type", "image")) return;
                if (n.attrText("width", &b)) |v| if (measure(v)) |l| {
                    if (n.tag != .canvas) s.width = l;
                };
                if (n.attrText("height", &b)) |v| if (measure(v)) |l| {
                    if (n.tag != .canvas) s.height = l;
                };
                if (n.tag == .canvas or n.tag == .img or n.tag == .video) if (n.attrNum("width")) |w| if (n.attrNum("height")) |h| {
                    if (w > 0 and h > 0) s.ratio = @floatCast(w / h);
                };
            },
            else => {},
        }
        switch (n.tag) {
            .table, .tr, .td, .th, .tbody, .thead, .body => {
                if (n.attrText("bgcolor", &b)) |v| if (st.color(v, cx)) |x| {
                    s.background = x;
                };
                if (n.isEl(.table)) {
                    if (n.attrNum("cellspacing")) |x| s.spacing = @splat(@floatCast(x));
                    if (n.attrNum("border")) |x| if (x > 0) {
                        s.border_w = @splat(@floatCast(x));
                        s.border_s = @splat(.outset);
                    };
                }
                if (n.isEl(.td) or n.isEl(.th)) if (n.up(.table)) |t| {
                    if (t.attrNum("cellpadding")) |x| s.padding = @splat(st.Len.of(@floatCast(x)));
                    if (t.attrNum("border")) |x| if (x > 0) {
                        s.border_w = @splat(1);
                        s.border_s = @splat(.inset);
                    };
                };
            },
            .font => {
                if (n.attrText("color", &b)) |v| if (st.color(v, cx)) |x| {
                    s.color = x;
                };
                if (n.attrNum("size")) |x| s.size = ([_]f32{ 10, 13, 16, 18, 24, 32, 48 })[@intFromFloat(std.math.clamp(x, 1, 7) - 1)];
            },

            else => {},
        }
        switch (n.tag) {
            .td, .th, .tr, .div, .p, .h1, .h2, .h3, .h4, .h5, .h6, .table => if (n.attrText("align", &b)) |v| {
                if (n.tag == .table) {
                    if (css.is(v, "center")) {
                        s.margin[1] = st.Len.auto;
                        s.margin[3] = st.Len.auto;
                    }
                } else if (css.is(v, "center")) s.@"align" = .center else if (css.is(v, "right")) s.@"align" = .right else if (css.is(v, "left")) s.@"align" = .left;
            },
            else => {},
        }
    }
    fn measure(v: []const u8) ?st.Len {
        const r = js.strings.decimalPrefix(css.trim(v)) orelse return null;
        const x: f32 = @floatCast(r.x);
        return if (std.mem.indexOfScalar(u8, v, '%') != null) .{ .pct = x } else st.Len.of(x);
    }
    fn svgHints(s: *Style, n: *Node, cx: *st.Ctx) void {
        // Drawings turn about the corner of the picture.
        if (n.tag != .svg) s.origin = .{ .{}, .{} };
        const l = n.attrs orelse return;
        for (0..2) |pass| for (l[0..n.n_attrs]) |a| {
            var nb: [64]u8 = undefined;
            const name = js.strings.toUtf8(a.name.chars(), &nb);
            const p = props.propOf(name) orelse continue;
            switch (p) {
                .fill, .stroke, .@"fill-opacity", .@"stroke-opacity", .@"stroke-width", .@"stroke-dasharray", .@"stroke-dashoffset", .@"stroke-linecap", .@"stroke-linejoin", .@"stroke-miterlimit", .@"fill-rule", .opacity, .@"text-anchor", .@"dominant-baseline", .@"font-family", .@"font-weight", .@"font-style", .@"letter-spacing", .visibility, .display, .@"stop-color", .@"stop-opacity", .@"pointer-events", .overflow, .@"clip-path", .@"alignment-baseline" => if (pass == 0) continue,
                .color, .@"font-size" => if (pass == 1) continue,
                .width, .height => if (pass == 0 or !(n.tag == .svg and n.parent != null and n.parent.?.ns != .svg)) continue,
                else => continue,
            }
            const c = a.v.chars();
            // Kept: fonts and url() stay slices.
            const b = cx.a.alloc(u8, c.len() * 3 + 2) catch return;
            var v: []const u8 = css.trim(js.strings.toUtf8(c, b));
            if ((p == .width or p == .height or p == .@"font-size") and st.number(v) != null) {
                @memcpy(b[v.len..][0..2], "px");
                v = b[0 .. v.len + 2];
            }
            _ = st.apply(s, p, v, cx) catch return;
            if (p == .color) cx.current = s.color;
            if (p == .@"font-size") cx.em = s.size;
        };
    }

    fn fixUp(s: *Style, parent: *const Style, n: ?*Node) void {
        if (s.position == .absolute or s.position == .fixed) s.float = .none;
        const item = switch (parent.display) {
            .flex, .inline_flex, .grid, .inline_grid => true,
            else => false,
        };
        const root = n != null and n.?.parent != null and n.?.parent.?.kind == .document;
        if (s.float != .none or s.position == .absolute or s.position == .fixed or item or root) s.display = switch (s.display) {
            .inline_, .inline_block, .flow_root => .block,
            .inline_flex => .flex,
            .inline_grid => .grid,
            .inline_table => .table,
            .row_group, .header_group, .footer_group, .row, .cell, .column, .column_group, .caption => .block,
            else => |d| d,
        };
        if (item) s.float = .none;
        // Browsers draw these by themselves, without borders and padding.
        if (n) |x| if (s.appearance and x.isEl(.input) and (x.attrIs("type", "checkbox") or x.attrIs("type", "radio"))) {
            s.padding = @splat(.{});
            s.border_s = @splat(.none);
        };
        if ((s.overflow_x == .visible or s.overflow_x == .clip) != (s.overflow_y == .visible or s.overflow_y == .clip)) {
            if (s.overflow_x == .visible) s.overflow_x = .auto;
            if (s.overflow_y == .visible) s.overflow_y = .auto;
        }
    }

    /// The style a node would have with this selector's element, for scripts
    /// that ask while nothing is laid out.
    pub fn alone(c: *Cascade, n: *Node) Error!*Style {
        try c.doc.vm.deep();
        const p: *const Style = if (n.parent) |q| (if (q.kind == .element) try c.alone(q) else if (q.is.shadow) try c.alone(q.content.?) else &.{ .display = .block }) else &.{ .display = .block };
        if (of(n)) |s| return s;
        if (n.kind == .element) {
            const r = n.root();
            c.tree = if (r.is.shadow) r else null;
            return c.compute(n, p);
        }
        const s = &(try c.mem().alloc(Style, 1))[0];
        s.* = p.child();
        return s;
    }

    // ── Motion ──────────────────────────────────────────────────────────────

    fn find(c: *Cascade, n: *Node, p: Prop, name: []const u8) ?*Running {
        if (!n.is.animated) return null;
        for (c.running[0..c.n_running]) |*r| if (r.node == n and r.prop == p and std.mem.eql(u8, r.name, name)) return r;
        return null;
    }
    fn begin(c: *Cascade, r: Running) ?*Running {
        if (c.n_running == c.running.len) return null;
        c.running[c.n_running] = r;
        c.running[c.n_running].node.is.animated = true;
        c.n_running += 1;
        return &c.running[c.n_running - 1];
    }
    /// Starts and carries over what moves on n; `old` is its style before.
    fn follow(c: *Cascade, n: *Node, old: ?*const Style, s: *Style) Error!void {
        const a = c.mem();
        for (s.animations) |*x| {
            if (x.name.len == 0) continue;
            const frames = c.sheets.framesOf(x.name) orelse continue;
            if (frames.len == 0) continue;
            const r = c.find(n, .custom, x.name) orelse c.begin(.{ .node = n, .name = x.name, .start = c.now }) orelse continue;
            // A pause keeps the time that has passed.
            if (r.how.paused and !x.paused) r.start = c.now - r.start else if (!r.how.paused and x.paused) r.start = c.now - r.start;
            r.how = x.*;
            r.name = x.name;
            r.seen = true;
            r.frames = frames;
            r.to = s;
            r.styles = try a.alloc(Style, frames.len);
            var cx = st.Ctx{ .a = a, .em = s.size, .rem = c.rem, .vw = c.media.w, .vh = c.media.h, .parent = s, .current = s.color, .lh = s.lineOf() orelse (s.size * 1.2), .letters = c.media.letters };
            for (frames, r.styles) |f, *q| {
                q.* = s.*;
                for (c.sheets.decls.items[f.decls..][0..f.n]) |d| {
                    if (d.prop == .custom) continue;
                    var v = d.value;
                    if (std.mem.indexOf(u8, v, "var(") != null) v = try c.fill(s.vars, v, 0, "") orelse continue;
                    _ = try st.apply(q, d.prop, v, &cx);
                }
            }
        }
        const o = old orelse return;
        if (o.display == .none) return;
        for (s.transitions) |*t| {
            if (t.off) continue;
            if (!t.any) {
                try c.change(n, o, s, t, t.prop);
                continue;
            }
            if (std.meta.eql(o.*, s.*)) continue;
            inline for (props.infos, 0..) |q, i| {
                const p: Prop = @enumFromInt(i);
                if (comptime q.f.len == 0 or std.mem.eql(u8, q.f, "ignored") or !st.canMove(p)) continue;
                // (the layers of a background are one)
                if (comptime std.mem.eql(u8, q.f, "bg") and p != .@"background-image") continue;
                if (!st.sameIn(p, o, s)) try c.change(n, o, s, t, p);
            }
        }
        // Those that go on although this restyle did not touch them
        for (c.running[0..c.n_running]) |*r| if (r.node == n and r.prop != .custom and !r.seen) {
            for (s.transitions) |t| if (t.any or t.prop == r.prop) {
                r.seen = true;
                r.from = try copyOf(a, r.from);
                r.to = s;
                break;
            };
        };
    }
    fn copyOf(a: *Arena, s: *const Style) Error!*const Style {
        const q = &(try a.alloc(Style, 1))[0];
        q.* = try st.keep(a, s.*);
        return q;
    }
    fn change(c: *Cascade, n: *Node, o: *const Style, s: *Style, t: *const st.Transition, p: Prop) Error!void {
        const a = c.mem();
        if (c.find(n, p, "")) |r| {
            if (st.sameIn(p, r.to, s)) return;
            // Turned round on the way: from where it is now.
            const q = &(try a.alloc(Style, 1))[0];
            q.* = try st.keep(a, o.*);
            st.blendIn(a, p, q, r.from, r.to, c.progress(r));
            const f = &(try a.alloc(Style, 1))[0];
            f.* = try st.keep(a, q.*);
            r.* = .{ .node = n, .prop = p, .start = c.now, .from = f, .to = s, .how = .{ .dur = t.dur, .delay = t.delay, .ease = t.ease } };
            return;
        }
        if (st.sameIn(p, o, s) or t.dur + t.delay <= 0) return;
        _ = c.begin(.{ .node = n, .prop = p, .start = c.now, .from = try copyOf(a, o), .to = s, .how = .{ .dur = t.dur, .delay = t.delay, .ease = t.ease } });
    }
    fn progress(c: *Cascade, r: *const Running) f32 {
        const t: f32 = @floatCast(c.now - r.start - r.how.delay);
        if (t <= 0) return 0;
        return r.how.ease.at(if (r.how.dur <= 0) 1 else @min(1, t / r.how.dur));
    }
    fn tell(c: *Cascade, n: *Node, kind: EventKind, name: []const u8, time: f32) void {
        if (c.n_events == c.events.len) return;
        c.events[c.n_events] = .{ .node = n, .kind = kind, .name = name, .time = time / 1000 };
        c.n_events += 1;
    }
    pub fn moving(c: *const Cascade) bool {
        for (c.running[0..c.n_running]) |r| if (!r.done and !r.how.paused) return true;
        return false;
    }

    /// Puts the values of this moment into the styles that move. The answer
    /// is what has to be done anew.
    pub fn tick(c: *Cascade) Error!void {
        if (c.n_running == 0) return;
        c.tick_mem.reset();
        const a = &c.tick_mem;
        var how = dom.Dirty.clean;
        for (c.running[0..c.n_running]) |*r| {
            const base = blk: {
                const s = of(r.node) orelse continue;
                break :blk s.base orelse s;
            };
            // (first of its node: start from the base again)
            const cur = of(r.node).?;
            if (cur == base) {
                const q = &(try c.mem().alloc(Style, 1))[0];
                q.* = base.*;
                q.base = base;
                r.node.style = q;
            } else if (firstOf(c, r)) {
                cur.* = base.*;
                cur.base = base;
            }
        }
        for (c.running[0..c.n_running]) |*r| {
            const s = of(r.node) orelse continue;
            if (s.base == null) continue;
            if (r.prop != .custom) {
                const t: f32 = @floatCast(c.now - r.start - r.how.delay);
                if (r.done) continue;
                const was = s.color;
                // (at the end nothing may lie in the memory of this moment)
                if (t >= r.how.dur) st.copy(r.prop, s, r.to) else st.blendIn(a, r.prop, s, r.from, r.to, c.progress(r));
                if (r.prop == .color) handDown(r.node, was, s.color);
                how = worse(how, if (st.paintOnly(r.prop)) .paint else .layout);
                if (t >= r.how.dur) {
                    r.done = true;
                    c.tell(r.node, .transition_end, props.nameOf(r.prop), r.how.dur);
                }
                continue;
            }
            const h = r.how;
            const passed: f32 = @floatCast(if (h.paused) r.start else c.now - r.start);
            const t = passed - h.delay;
            const total = h.dur * h.count;
            const over = h.dur <= 0 or t >= total;
            if (t < 0 and h.fill != .backwards and h.fill != .both) continue;
            if (t >= 0 and r.round < 0) {
                c.tell(r.node, .animation_start, r.name, 0);
                r.round = 0;
            }
            if (over) {
                if (!r.done) {
                    c.tell(r.node, .animation_end, r.name, total);
                    r.done = true;
                    how = worse(how, .layout);
                }
                if (h.fill != .forwards and h.fill != .both) continue;
            }
            const at = if (over) h.count else @max(0, t) / h.dur;
            var round = @floor(at);
            var x = at - round;
            if (over and x == 0 and at > 0) {
                round -= 1;
                x = 1;
            }
            if (!over and round > r.round and t >= 0) {
                r.round = round;
                c.tell(r.node, .animation_round, r.name, round * h.dur);
            }
            const odd = @mod(round, 2) == 1;
            const back = switch (h.dir) {
                .normal => false,
                .reverse => true,
                .alternate => odd,
                .alternate_reverse => !odd,
            };
            if (back) x = 1 - x;
            // Each property between the two frames around that name it
            for (r.frames, 0..) |f, i| next: for (c.sheets.decls.items[f.decls..][0..f.n]) |d| {
                if (d.prop == .custom) continue;
                for (r.frames[0..i]) |g| for (c.sheets.decls.items[g.decls..][0..g.n]) |e| if (e.prop == d.prop) continue :next;
                var lo: ?usize = null;
                var hi: ?usize = null;
                for (r.frames, 0..) |g, k| for (c.sheets.decls.items[g.decls..][0..g.n]) |e| if (e.prop == d.prop) {
                    if (g.at <= x) lo = k;
                    if (g.at > x and hi == null) hi = k;
                };
                const from = if (lo) |k| &r.styles[k] else s.base.?;
                const to = if (hi) |k| &r.styles[k] else if (lo != null and r.frames[lo.?].at >= 1) from else s.base.?;
                const p0 = if (lo) |k| r.frames[k].at else 0;
                const p1 = if (hi) |k| r.frames[k].at else 1;
                const u = if (p1 > p0) (x - p0) / (p1 - p0) else 0;
                var e = h.ease;
                if (lo) |k| for (c.sheets.decls.items[r.frames[k].decls..][0..r.frames[k].n]) |q| if (q.prop == .@"animation-timing-function") {
                    e = st.ease(q.value) orelse e;
                };
                if (d.prop == .@"animation-timing-function") continue;
                const was = s.color;
                st.blendIn(a, d.prop, s, from, to, e.at(u));
                if (d.prop == .color) handDown(r.node, was, s.color);
                if (!over) how = worse(how, if (st.paintOnly(d.prop)) .paint else .layout);
            };
        }
        // Transitions that are over leave.
        var k: usize = 0;
        for (c.running[0..c.n_running]) |r| if (!(r.done and r.prop != .custom)) {
            c.running[k] = r;
            k += 1;
        };
        c.n_running = k;
        c.doc.soil(how);
    }
    /// Those inside that have the colour from n change with it.
    fn handDown(n: *Node, was: st.Color, now: st.Color) void {
        if (std.meta.eql(was, now)) return;
        var x = n.firstSeen();
        while (x) |y| {
            if (of(y)) |s| if (std.meta.eql(s.color, was)) {
                s.color = now;
                x = y.afterSeen(n);
                continue;
            };
            x = y.pastSeen(n);
        }
    }
    fn firstOf(c: *Cascade, r: *const Running) bool {
        for (c.running[0..c.n_running]) |*q| {
            if (q == r) return true;
            if (q.node == r.node) return false;
        }
        return true;
    }
};
fn worse(a: dom.Dirty, b: dom.Dirty) dom.Dirty {
    return if (@intFromEnum(a) > @intFromEnum(b)) a else b;
}
