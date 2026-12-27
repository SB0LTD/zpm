//! The document: a tree of nodes. A node is a cell of the script engine's
//! memory and its own script object, so it lives as long as the tree or a
//! script holds it.
const std = @import("std");
const js = @import("js");
const Vm = js.Vm;
const Value = js.Value;
const Object = js.Object;
const String = js.String;
const Error = js.Error;

pub const Kind = enum(u8) { element = 1, text = 3, comment = 8, document = 9, doctype = 10, fragment = 11 };

/// The elements that mean something to the engine.
pub const Tag = enum(u16) {
    other,
    // zig fmt: off
    a, abbr, address, area, article, aside, audio, b, base, bdi, bdo, blockquote, body, br, button, canvas,
    caption, center, cite, code, col, colgroup, datalist, dd, del, details, dfn, dialog, dir, div, dl, dt, em, embed,
    fieldset, figcaption, figure, font, footer, form, frame, frameset, h1, h2, h3, h4, h5, h6, head, header, hgroup, hr, html,
    i, iframe, image, img, input, ins, kbd, label, legend, li, link, listing, main, map, mark, marquee, menu, meta,
    meter, nav, nobr, noembed, noframes, noscript, object, ol, optgroup, option, output, p, param, picture,
    plaintext, pre, progress, q, rb, rp, rt, rtc, ruby, s, samp, script, search, section, select, slot, small, source, span,
    strike, strong, style, sub, summary, sup, table, tbody, td, template, textarea, tfoot, th, thead, time, title, tr,
    track, tt, u, ul, @"var", video, wbr, xmp, applet, big, basefont, bgsound,
    // SVG
    svg, g, path, rect, circle, ellipse, line, polyline, polygon, text, tspan, defs, use, linearGradient, radialGradient, stop,
    clipPath, symbol, mask, pattern, filter, foreignObject, desc, textPath, marker, animate, animateTransform, math,
    // zig fmt: on
};
const tags = blk: {
    const names = @typeInfo(Tag).@"enum".field_names;
    var kv: [names.len - 1]struct { []const u8, Tag } = undefined;
    for (names[1..], 0..) |n, i| kv[i] = .{ n, @enumFromInt(i + 1) };
    break :blk std.StaticStringMap(Tag).initComptime(kv);
};
pub fn tagOf(name: []const u8) Tag {
    return tags.get(name) orelse .other;
}

pub const Attr = extern struct { name: *String, v: *String };
pub const Namespace = enum(u8) { html, svg, math };

pub const Node = extern struct {
    obj: Object,
    kind: Kind,
    ns: Namespace,
    tag: Tag,
    /// connected, script started, checked, and so on
    is: Is,
    /// Lower-case (SVG: as written) name; the target of nothing for text.
    name: ?*String,
    /// The text of text and comments; what a form field holds.
    data: ?*String,
    parent: ?*Node,
    first: ?*Node,
    last: ?*Node,
    prev: ?*Node,
    next: ?*Node,
    attrs: ?[*]Attr,
    n_attrs: u32,
    cap_attrs: u32,
    id: ?*String,
    classes: ?[*]*String,
    n_classes: u32,
    /// Selected part of a field's text; `sel_end` is where the caret is.
    sel_start: u32,
    sel_end: u32,
    index: i32,
    /// For things.sig: its number, and what it was when it was last told.
    number: u32,
    seal: u32,
    scroll_x: f32,
    scroll_y: f32,
    /// Listeners and other things the script side keeps.
    notes: Value,
    /// Belongs to the layout of the moment.
    style: ?*anyopaque,
    box: ?*anyopaque,
    /// Pixels of a canvas, a picture, a frame's page.
    extra: ?*anyopaque,
    /// Content of a template; the host of a shadow root.
    content: ?*Node,
    /// The shadow root of an element.
    shade: ?*Node,

    pub const Is = packed struct(u32) {
        connected: bool = false,
        started: bool = false, // script
        checked: bool = false,
        dirty_checked: bool = false,
        dirty_value: bool = false,
        selected: bool = false,
        mixed: bool = false, // indeterminate
        animated: bool = false,
        shadow: bool = false,
        listens: bool = false,
        modal: bool = false,
        /// Of a field: its text does not fit `pattern`; a script said no.
        mismatch: bool = false,
        refused: bool = false,
        open: bool = false,
        /// Between the ends of what is marked, while that is being shown.
        marked: bool = false,
        _: u17 = 0,
    };

    pub fn from(v: Value) ?*Node {
        const o = v.object() orelse return null;
        if (o.class != .host or !o.flags.host) return null;
        return @ptrCast(@alignCast(o));
    }
    pub fn value(n: *Node) Value {
        return Value.obj(&n.obj);
    }
    pub fn isEl(n: *const Node, t: Tag) bool {
        return n.kind == .element and n.tag == t and n.ns == .html;
    }
    pub fn attr(n: *const Node, name: []const u8) ?*String {
        const l = n.attrs orelse return null;
        for (l[0..n.n_attrs]) |a| if (a.name.chars().is(name)) return a.v;
        return null;
    }
    pub fn attrAtom(n: *const Node, name: *String) ?*String {
        const l = n.attrs orelse return null;
        for (l[0..n.n_attrs]) |a| if (a.name == name) return a.v;
        return null;
    }
    pub fn has(n: *const Node, name: []const u8) bool {
        return n.attr(name) != null;
    }
    pub fn attrIs(n: *const Node, name: []const u8, v: []const u8) bool {
        const s = n.attr(name) orelse return false;
        return same(s.chars(), v);
    }
    /// The attribute as UTF-8 in `buf`.
    pub fn attrText(n: *const Node, name: []const u8, buf: []u8) ?[]const u8 {
        const s = n.attr(name) orelse return null;
        return js.strings.toUtf8(s.chars(), buf);
    }
    pub fn attrNum(n: *const Node, name: []const u8) ?f64 {
        const s = n.attr(name) orelse return null;
        var b: [64]u8 = undefined;
        const t = std.mem.trim(u8, js.strings.toUtf8(s.chars(), &b), " \t\n\r");
        return if (js.strings.decimalPrefix(t)) |r| r.x else null;
    }
    pub fn classList(n: *const Node) []*String {
        return if (n.classes) |c| c[0..n.n_classes] else &.{};
    }
    pub fn contains(n: *const Node, o0: ?*const Node) bool {
        var o = o0;
        while (o) |x| : (o = x.parent) if (x == n) return true;
        return false;
    }
    /// Where its children are written: a template's lie in its content.
    pub fn holder(n: *Node) *Node {
        return if (n.kind == .element) n.content orelse n else n;
    }

    // What is seen of a page with shadow trees: an element that has one shows
    // that instead of its children, and a <slot> in it shows those.

    pub fn root(n0: *Node) *Node {
        var n = n0;
        while (n.parent) |p| n = p;
        return n;
    }
    /// Whose child it is on the screen; null: nobody's.
    pub fn over(n: *Node) ?*Node {
        const p = n.parent orelse return null;
        if (p.is.shadow) return p.content;
        return if (p.shade != null) n.slotOf() else p;
    }
    /// The first slot of its name in the shadow tree it stands before.
    pub fn slotOf(n: *Node) ?*Node {
        const s = (n.parent orelse return null).shade orelse return null;
        if (n.kind != .element and n.kind != .text) return null;
        const name = if (n.kind == .element) n.attr("slot") else null;
        var x: ?*Node = s.first;
        while (x) |y| : (x = y.after(s)) if (y.isEl(.slot) and sameName(y.attr("name"), name)) return y;
        return null;
    }
    fn sameName(a: ?*String, b: ?*String) bool {
        const x = if (a) |q| q.len else 0;
        if (x != if (b) |q| q.len else 0) return false;
        return x == 0 or a.?.chars().eql(b.?.chars());
    }
    fn slotted(first: ?*Node, s: *Node) ?*Node {
        var x = first;
        while (x) |y| : (x = y.next) if (y.slotOf() == s) return y;
        return null;
    }
    pub fn firstSeen(n: *Node) ?*Node {
        if (n.shade) |s| return s.first;
        if (n.isEl(.slot)) {
            const r = n.root();
            if (r.is.shadow) if (slotted(r.content.?.first, n)) |x| return x;
        }
        return n.first;
    }
    pub fn nextSeen(n: *Node) ?*Node {
        const p = n.parent orelse return null;
        return if (p.shade != null) slotted(n.next, n.slotOf() orelse return null) else n.next;
    }
    /// As after() and past(), of what is seen.
    pub fn afterSeen(n: *Node, top: *Node) ?*Node {
        return n.firstSeen() orelse n.pastSeen(top);
    }
    pub fn pastSeen(n0: *Node, top: *Node) ?*Node {
        var n = n0;
        while (n != top) {
            if (n.nextSeen()) |x| return x;
            n = n.over() orelse return null;
        }
        return null;
    }
    pub fn containsSeen(n: *Node, o0: ?*Node) bool {
        var o = o0;
        while (o) |x| : (o = x.over()) if (x == n) return true;
        return false;
    }
    /// The next of all below `top`, shadow trees with their roots included.
    pub fn every(n0: *Node, top: *Node) ?*Node {
        if (n0.shade) |s| return s;
        if (n0.first) |c| return c;
        var n = n0;
        while (n != top) {
            if (n.is.shadow) {
                n = n.content.?;
                if (n.first) |c| return c;
                continue;
            }
            if (n.next) |x| return x;
            n = n.parent orelse return null;
        }
        return null;
    }
    /// The next node in tree order below `top`.
    pub fn after(n: *Node, top: *Node) ?*Node {
        if (n.first) |c| return c;
        return n.past(top);
    }
    pub fn past(n0: *Node, top: *Node) ?*Node {
        var n = n0;
        while (n != top) {
            if (n.next) |x| return x;
            n = n.parent orelse return null;
        }
        return null;
    }
    pub fn nextEl(n: *const Node) ?*Node {
        var c = n.next;
        while (c) |x| : (c = x.next) if (x.kind == .element) return x;
        return null;
    }
    pub fn prevEl(n: *const Node) ?*Node {
        var c = n.prev;
        while (c) |x| : (c = x.prev) if (x.kind == .element) return x;
        return null;
    }
    pub fn firstEl(n: *const Node) ?*Node {
        var c = n.first;
        while (c) |x| : (c = x.next) if (x.kind == .element) return x;
        return null;
    }
    pub fn up(n: *const Node, t: Tag) ?*Node {
        var p = n.parent;
        while (p) |x| : (p = x.parent) if (x.isEl(t)) return x;
        return null;
    }
};

/// Letters of either case are the same.
pub fn same(c: js.value.Chars, s: []const u8) bool {
    if (c.len() != s.len) return false;
    for (s, 0..) |x, i| {
        const u = c.at(i);
        if (u > 127 or std.ascii.toLower(@intCast(u)) != std.ascii.toLower(x)) return false;
    }
    return true;
}

pub const Dirty = enum(u8) { clean, paint, layout, style };
/// What happened to the tree, for observers and new scripts.
pub const Change = enum { inserted, removed, attribute, text };

pub const Doc = struct {
    vm: *Vm,
    /// Prototypes of the nodes' script objects, made by the bindings.
    protos: ?*const fn (doc: *Doc, n: *const Node) *Object = null,
    node: *Node = undefined,
    dirty: Dirty = .style,
    /// Some <style> or <link> changed.
    sheets_dirty: bool = true,
    quirks: bool = false,
    /// Counts what happened to the tree.
    version: u32 = 0,
    /// Somebody wants to know of every change, also of texts.
    watched: bool = false,
    hook: ?*const fn (doc: *Doc, what: Change, n: *Node, parent: ?*Node, name: ?*String, old: ?*String) Error!void = null,

    pub fn init(d: *Doc, vm: *Vm) Error!void {
        d.vm = vm;
        d.node = try d.new(.document, null);
        d.node.is.connected = true;
    }
    pub fn soil(d: *Doc, how: Dirty) void {
        if (@intFromEnum(how) > @intFromEnum(d.dirty)) d.dirty = how;
    }

    pub fn new(d: *Doc, kind: Kind, name: ?*String) Error!*Node {
        const c = try d.vm.alloc(.object, @sizeOf(Node));
        const n: *Node = @ptrCast(@alignCast(c));
        n.obj.class = .host;
        n.obj.flags = .{ .host = true };
        n.kind = kind;
        n.name = name;
        n.notes = Value.undef;
        if (d.protos) |f| n.obj.proto = f(d, n) else n.obj.proto = d.vm.proto.object;
        return n;
    }
    pub fn element(d: *Doc, name: []const u8, ns: Namespace) Error!*Node {
        const n = try d.new(.element, try js.strings.atom(d.vm, name));
        n.tag = tagOf(name);
        n.ns = ns;
        if (d.protos) |f| n.obj.proto = f(d, n);
        if (n.isEl(.form)) n.obj.flags.exotic = true;
        if (n.isEl(.template)) n.content = try d.new(.fragment, null);
        return n;
    }
    pub fn text(d: *Doc, s: *String) Error!*Node {
        const n = try d.new(.text, null);
        n.data = try js.strings.flat(d.vm, s);
        return n;
    }

    pub fn trace(vm: *Vm, o: *Object) void {
        const n: *Node = @ptrCast(@alignCast(o));
        inline for (.{ "name", "data", "id", "parent", "first", "last", "prev", "next", "content", "shade" }) |f| vm.markPtr(@field(n, f));
        vm.markBody(n.attrs);
        if (n.attrs) |l| for (l[0..n.n_attrs]) |a| {
            vm.heap.mark(@ptrCast(a.name));
            vm.heap.mark(@ptrCast(a.v));
        };
        vm.markBody(n.classes);
        for (n.classList()) |c| vm.heap.mark(@ptrCast(c));
        vm.markValue(n.notes);
    }

    // ── The tree ────────────────────────────────────────────────────────────

    pub fn remove(d: *Doc, n: *Node) Error!void {
        const p = n.parent orelse return;
        d.version +%= 1;
        if (n.prev) |x| x.next = n.next else p.first = n.next;
        if (n.next) |x| x.prev = n.prev else p.last = n.prev;
        n.prev = null;
        n.next = null;
        n.parent = null;
        if (p.is.connected) {
            d.connect(n, false);
            d.soil(.style);
        }
        if (d.hook) |h| try h(d, .removed, n, p, null, null);
    }
    fn connect(d: *Doc, top: *Node, on: bool) void {
        var n: ?*Node = top;
        while (n) |x| : (n = x.every(top)) {
            x.is.connected = on;
            if (!on) {
                x.box = null;
                x.style = null;
            }
            if (x.kind == .element and (x.tag == .style or x.tag == .link)) d.sheets_dirty = true;
        }
    }
    /// Puts n (or the children of a fragment) before `ref`, or at the end.
    pub fn insert(d: *Doc, p: *Node, n: *Node, ref: ?*Node) Error!void {
        if (n.kind == .fragment) {
            while (n.first) |c| try d.insert(p, c, ref);
            return;
        }
        if (ref == n) return;
        if (n.parent != null) try d.remove(n);
        d.version +%= 1;
        n.parent = p;
        n.next = ref;
        if (ref) |r| {
            n.prev = r.prev;
            if (r.prev) |x| x.next = n else p.first = n;
            r.prev = n;
        } else {
            n.prev = p.last;
            if (p.last) |x| x.next = n else p.first = n;
            p.last = n;
        }
        if (p.is.connected) {
            d.connect(n, true);
            d.soil(.style);
        }
        if (p.isEl(.style) and p.is.connected) d.sheets_dirty = true;
        if (d.hook) |h| try h(d, .inserted, n, p, null, null);
    }
    pub fn append(d: *Doc, p: *Node, n: *Node) Error!void {
        return d.insert(p, n, null);
    }
    pub fn clear(d: *Doc, p: *Node) Error!void {
        while (p.first) |c| try d.remove(c);
        if (p.isEl(.style)) d.sheets_dirty = true;
    }

    // ── Attributes ──────────────────────────────────────────────────────────

    pub fn setAttr(d: *Doc, n: *Node, name: *String, v0: *String) Error!void {
        const vm = d.vm;
        const v = try js.strings.flat(vm, v0);
        var old: ?*String = null;
        found: {
            if (n.attrs) |l| for (l[0..n.n_attrs]) |*a| if (a.name == name) {
                old = a.v;
                a.v = v;
                break :found;
            };
            if (n.n_attrs == n.cap_attrs) {
                const cap = if (n.cap_attrs == 0) 4 else n.cap_attrs * 2;
                const c = try vm.alloc(.raw, 8 + @as(usize, cap) * @sizeOf(Attr));
                const l: [*]Attr = @ptrFromInt(@intFromPtr(c) + 8);
                if (n.attrs) |o| @memcpy(l[0..n.n_attrs], o[0..n.n_attrs]);
                n.attrs = l;
                n.cap_attrs = cap;
            }
            n.attrs.?[n.n_attrs] = .{ .name = name, .v = v };
            n.n_attrs += 1;
        }
        try d.attrChanged(n, name, v);
        if (d.hook) |h| try h(d, .attribute, n, n.parent, name, old);
    }
    pub fn setAttrText(d: *Doc, n: *Node, name: []const u8, v: []const u8) Error!void {
        const s = try js.strings.utf8(d.vm, v);
        return d.setAttr(n, try js.strings.atom(d.vm, name), s);
    }
    pub fn removeAttr(d: *Doc, n: *Node, name: *String) Error!void {
        const l = (n.attrs orelse return)[0..n.n_attrs];
        for (l, 0..) |a, i| if (a.name == name) {
            std.mem.copyForwards(Attr, l[i .. l.len - 1], l[i + 1 ..]);
            n.n_attrs -= 1;
            try d.attrChanged(n, name, null);
            if (d.hook) |h| try h(d, .attribute, n, n.parent, name, a.v);
            return;
        };
    }
    fn attrChanged(d: *Doc, n: *Node, name: *String, v: ?*String) Error!void {
        const c = name.chars();
        d.version +%= 1;
        if (c.is("id")) n.id = if (v) |x| try js.strings.intern(d.vm, x) else null;
        if (c.is("class")) try d.readClasses(n, v);
        if (n.isEl(.input) or n.isEl(.option)) {
            if (c.is("checked") and !n.is.dirty_checked) n.is.checked = v != null;
            if (c.is("selected") and !n.is.dirty_checked) n.is.selected = v != null;
        }
        if (n.isEl(.input) and c.is("value") and !n.is.dirty_value) n.data = v;
        if (!n.is.connected) return;
        if (n.isEl(.link) or n.isEl(.style)) d.sheets_dirty = true;
        d.soil(.style);
    }
    fn readClasses(d: *Doc, n: *Node, v: ?*String) Error!void {
        n.classes = null;
        n.n_classes = 0;
        const c = (v orelse return).chars();
        var count: u32 = 0;
        for (0..2) |pass| {
            var i: usize = 0;
            var k: u32 = 0;
            while (i < c.len()) {
                while (i < c.len() and isBlank(c.at(i))) i += 1;
                const from = i;
                while (i < c.len() and !isBlank(c.at(i))) i += 1;
                if (i == from) break;
                if (pass == 1) {
                    n.classes.?[k] = try js.strings.internChars(d.vm, c.sub(from, i), null);
                    n.n_classes = k + 1;
                }
                k += 1;
            }
            if (k == 0) return;
            if (pass == 0) {
                count = k;
                const cell = try d.vm.alloc(.raw, 8 + 8 * @as(usize, count));
                n.classes = @ptrFromInt(@intFromPtr(cell) + 8);
            }
        }
    }

    // ── Text ────────────────────────────────────────────────────────────────

    pub fn setData(d: *Doc, n: *Node, s0: *String) Error!void {
        const s = try js.strings.flat(d.vm, s0);
        const old = n.data;
        if (old) |o| if (o == s or o.chars().eql(s.chars())) return;
        n.data = s;
        if (n.is.connected) d.soil(.style);
        if (n.parent) |p| if (p.isEl(.style)) {
            d.sheets_dirty = true;
        };
        if (d.hook) |h| try h(d, .text, n, n.parent, null, old);
    }
    pub fn textInto(top: *Node, b: *js.strings.Builder) Error!void {
        var n: ?*Node = top;
        while (n) |x| : (n = x.after(top)) if (x.kind == .text) try b.str(x.data.?);
    }
    pub fn textOf(d: *Doc, top: *Node) Error!*String {
        if (top.kind != .element and top.kind != .fragment) return top.data orelse d.vm.empty;
        if (top.first) |f| if (f.next == null and f.kind == .text) return f.data.?;
        var b = js.strings.Builder{ .vm = d.vm };
        try textInto(top, &b);
        return b.done();
    }
    /// All its children give way to one text.
    pub fn setText(d: *Doc, n: *Node, s: *String) Error!void {
        if (n.kind == .text or n.kind == .comment) return d.setData(n, s);
        // The same text node keeps its place in this common case.
        if (n.first) |f| if (f.next == null and f.kind == .text and s.len > 0 and !d.watched) return d.setData(f, s);
        try d.clear(n);
        if (s.len > 0) try d.append(n, try d.text(s));
    }

    // ── Out as HTML ─────────────────────────────────────────────────────────

    pub fn html(d: *Doc, top: *Node, outer: bool) Error!*String {
        var b = js.strings.Builder{ .vm = d.vm };
        if (outer) try write(&b, top) else try writeChildren(&b, top);
        return b.done();
    }
    fn writeChildren(b: *js.strings.Builder, n: *Node) Error!void {
        var c = n.holder().first;
        while (c) |x| : (c = x.next) try write(b, x);
    }
    fn write(b: *js.strings.Builder, n: *Node) Error!void {
        try b.vm.deep();
        switch (n.kind) {
            .text => if (n.parent != null and isRaw(n.parent.?)) try b.str(n.data.?) else try escape(b, n.data.?, false),
            .comment => {
                try b.ascii("<!--");
                try b.str(n.data.?);
                try b.ascii("-->");
            },
            .doctype => try b.ascii("<!DOCTYPE html>"),
            .document, .fragment => try writeChildren(b, n),
            .element => {
                try b.ascii("<");
                try b.str(n.name.?);
                if (n.attrs) |l| for (l[0..n.n_attrs]) |a| {
                    try b.ascii(" ");
                    try b.str(a.name);
                    try b.ascii("=\"");
                    try escape(b, a.v, true);
                    try b.ascii("\"");
                };
                try b.ascii(">");
                if (n.ns == .html and isVoid(n.tag)) return;
                try writeChildren(b, n);
                try b.ascii("</");
                try b.str(n.name.?);
                try b.ascii(">");
            },
        }
    }
    fn escape(b: *js.strings.Builder, s: *String, quoted: bool) Error!void {
        const c = s.chars();
        var from: usize = 0;
        for (0..c.len()) |i| {
            const with = switch (c.at(i)) {
                '&' => "&amp;",
                0xA0 => "&nbsp;",
                '<' => if (quoted) continue else "&lt;",
                '>' => if (quoted) continue else "&gt;",
                '"' => if (quoted) "&quot;" else continue,
                else => continue,
            };
            try b.chars(c.sub(from, i));
            try b.ascii(with);
            from = i + 1;
        }
        try b.chars(c.sub(from, c.len()));
    }

    /// A copy; `deep` with everything inside.
    pub fn clone(d: *Doc, n: *Node, deep: bool) Error!*Node {
        try d.vm.deep();
        const c = try d.new(n.kind, n.name);
        c.tag = n.tag;
        c.ns = n.ns;
        c.data = n.data;
        c.is = .{ .checked = n.is.checked, .selected = n.is.selected, .dirty_value = n.is.dirty_value, .dirty_checked = n.is.dirty_checked };
        if (d.protos) |f| c.obj.proto = f(d, c);
        if (n.attrs) |l| for (0..n.n_attrs) |i| try d.setAttr(c, l[i].name, l[i].v);
        if (n.isEl(.template)) if (n.content) |t| { c.content = if (deep) try d.clone(t, true) else try d.new(.fragment, null); };
        if (deep) {
            var k = n.first;
            while (k) |x| : (k = x.next) try d.append(c, try d.clone(x, true));
        }
        return c;
    }
    pub fn attachShade(d: *Doc, n: *Node) Error!*Node {
        const s = try d.new(.fragment, null);
        s.is = .{ .shadow = true, .connected = n.is.connected };
        s.content = n;
        if (d.protos) |f| s.obj.proto = f(d, s);
        n.shade = s;
        if (n.is.connected) d.soil(.style);
        return s;
    }
    pub fn find(d: *Doc, t: Tag) ?*Node {
        var n: ?*Node = d.node;
        while (n) |x| : (n = x.after(d.node)) if (x.isEl(t)) return x;
        return null;
    }
    pub fn byId(top: *Node, id: *String) ?*Node {
        var n: ?*Node = top;
        while (n) |x| : (n = x.after(top)) if (x.id == id and x.kind == .element) return x;
        return null;
    }
};

pub fn isBlank(c: u32) bool {
    return c == ' ' or (c >= 9 and c <= 13 and c != 11);
}
pub fn isVoid(t: Tag) bool {
    return switch (t) {
        .area, .base, .br, .col, .embed, .hr, .img, .input, .link, .meta, .source, .track, .wbr, .param, .frame, .basefont, .bgsound => true,
        else => false,
    };
}
pub fn isRaw(n: *const Node) bool {
    return n.ns == .html and switch (n.tag) {
        .style, .script, .xmp, .iframe, .noembed, .noframes, .plaintext => true,
        else => false,
    };
}
