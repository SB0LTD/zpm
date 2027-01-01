//! What web.js calls: the tree, styles and places of a page as scripts see
//! them. `$` holds the functions of `Do`; those of nodes stand on their
//! prototypes.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const png = @import("png_encode");
const page = @import("page.sig");
const dom = @import("dom.sig");
const html = @import("html.sig");
const css = @import("css.sig");
const props = @import("props.sig");
const st = @import("style.sig");
const boxes = @import("boxes.sig");
const cascade = @import("cascade.sig");
const forms = @import("forms.sig");
const url_mod = @import("url.sig");
const shown = @import("shown.sig");
const drawing = @import("drawing.sig");
pub const canvas = @import("canvas.sig");
const hear = @import("hear.sig");
const Page = page.Page;
const Node = dom.Node;
const Vm = js.Vm;
const Value = js.Value;
const Object = js.Object;
const String = js.String;
const Error = js.Error;
const Rect = boxes.Rect;
const arg = js.builtins.arg;

/// An object whose properties are read from the page when asked for.
pub const Live = extern struct {
    obj: Object,
    what: enum(u32) { style, computed, data, list, sound, names },
    mode: u32,
    node: ?*Node,
    /// Name of a class or tag that a list is of; the pseudo-element.
    arg: Value,
    items: ?*Object,
    version: u32,
    fn from(o: *Object) ?*Live {
        return if (o.class == .host and o.flags.exotic and !o.flags.host) @ptrCast(@alignCast(o)) else null;
    }
};
fn live(vm: *Vm, proto: *Object, what: @FieldType(Live, "what"), n: ?*Node, mode: u32, a: Value) Error!Value {
    const l: *Live = @ptrCast(@alignCast(try vm.alloc(.object, @sizeOf(Live))));
    l.obj.class = .host;
    l.obj.flags = .{ .exotic = true };
    l.obj.proto = proto;
    l.what = what;
    l.node = n;
    l.mode = mode;
    l.arg = a;
    l.version = std.math.maxInt(u32);
    return Value.obj(&l.obj);
}

/// A node of the mixer: it lives as long as this object is seen.
pub fn soundHandle(vm: *Vm, index: u32, serial: u32) Error!Value {
    const x = try live(vm, vm.proto.object, .sound, null, index, Value.undef);
    Live.from(x.asObj()).?.version = serial;
    return x;
}
pub fn soundOf(x: Value) ?*Live {
    const l = Live.from(x.object() orelse return null) orelse return null;
    return if (l.what == .sound) l else null;
}

pub fn install(p: *Page) Error!void {
    const vm = &p.vm;
    const o = try vm.newObject();
    inline for (@typeInfo(Do).@"struct".decl_names) |name| try vm.method(o, name, @field(Do, name), 0);
    try hear.install(vm, o);
    const f = try vm.evaluate(@embedFile("web.js"), "web.js", 1, .eval);
    const r = try vm.call(f, Value.undef, &.{ Value.obj(o), Value.obj(vm.global) });
    vm.extra_roots[22] = r;
    inline for (@typeInfo(page.Hook).@"enum".field_names, 0..) |name, i| p.js[i] = try vm.getName(r, name);
    inline for (.{ .{ "text", "Text" }, .{ "comment", "Comment" }, .{ "doctype", "DocumentType" }, .{ "fragment", "DocumentFragment" }, .{ "shadow", "ShadowRoot" }, .{ "document", "HTMLDocument" }, .{ "element", "HTMLElement" }, .{ "unknown", "HTMLUnknownElement" }, .{ "svg", "SVGElement" }, .{ "math", "MathMLElement" } }) |x|
        p.protos.set(@field(Page.ProtoOf, x[0]), try protoOf(vm, r, x[1]));
    p.style_proto = try protoOf(vm, r, "CSSStyleDeclaration");
    // The document was there before its prototype.
    p.doc.node.obj.proto = p.protos.get(.document);
    if (p.boss != null) return;
    // Named elements lie behind all that the window has of its own.
    const w = vm.global.proto.?;
    const x = try live(vm, w.proto.?, .names, null, 0, Value.undef);
    try js.object.set(vm, x.asObj(), Value.sym(vm.sym.toStringTag), try vm.str("WindowProperties"), .{ .writable = false, .enumerable = false });
    p.named_ids = try vm.bare(null);
    Live.from(x.asObj()).?.items = p.named_ids;
    vm.extra_roots[29] = x;
    w.proto = x.asObj();
    p.doc.node.obj.flags.exotic = true;
}
/// The name by which scripts may ask the window and the document for it.
fn nameOf(n: *const Node) ?*String {
    return if (n.ns == .html) switch (n.tag) {
        .embed, .form, .img, .object, .iframe => n.attr("name"),
        else => null,
    } else null;
}
/// Its id counts for the document, too.
fn idCounts(n: *const Node) bool {
    return n.isEl(.object) or (n.isEl(.img) and n.has("name"));
}
/// Remembers that something had this name: 1 for the window, 2 for the document.
pub fn note(p: *Page, n: *Node) Error!void {
    const o = p.named_ids orelse return;
    const vm = &p.vm;
    for ([_]?*String{ n.id, nameOf(n) }, [_]i32{ if (idCounts(n)) 3 else 1, 3 }) |s, whose| if (s) |t| {
        const k = try js.strings.keyOf(vm, Value.str(t));
        if (!k.isString() or t.len == 0) continue;
        const was = if (js.object.find(o, k)) |x| x.v.asInt() else 0;
        if (was | whose != was) try js.object.set(vm, o, k, Value.int(was | whose), .{});
    };
}
fn findNamed(vm: *Vm, key: Value, whose: i32) Error!?Value {
    const p = Page.of(vm);
    if (!key.isString()) return null;
    const known = js.object.find(p.named_ids orelse return null, key) orelse return null;
    if (known.v.asInt() & whose == 0) return null;
    const c = key.asStr().chars();
    var x: ?*Node = p.doc.node;
    while (x) |n| : (x = n.after(p.doc.node)) {
        if (n.kind != .element) continue;
        const called = if (nameOf(n)) |s| s.chars().eql(c) else false;
        if (called and n.isEl(.iframe)) return try vm.getName(n.value(), "contentWindow");
        if (called or (n.id == key.asStr() and (whose == 1 or idCounts(n)))) return n.value();
    }
    return null;
}
/// On the prototypes, before web.js builds on them.
fn onPrototypes(vm: *Vm, node: *Object, element: *Object, style: *Object, ctx: *Object) Error!void {
    inline for (@typeInfo(OfNode).@"struct".decl_names) |name| try vm.method(node, name, @field(OfNode, name), 1);
    inline for (@typeInfo(OfElement).@"struct".decl_names) |name| try vm.method(element, name, @field(OfElement, name), 1);
    inline for (@typeInfo(OfStyle).@"struct".decl_names) |name| try vm.method(style, name, @field(OfStyle, name), 1);
    inline for (.{ "parentNode", "parentElement", "firstChild", "lastChild", "nextSibling", "previousSibling", "nodeType", "nodeName", "isConnected" }) |name| try vm.getter(node, try vm.key(name), name, @field(Get, name), null);
    inline for (.{ "nodeValue", "textContent" }) |name| try vm.getter(node, try vm.key(name), name, @field(Get, name), @field(Set, name));
    inline for (.{ "tagName", "localName", "firstElementChild", "lastElementChild", "nextElementSibling", "previousElementSibling", "childElementCount" }) |name| try vm.getter(element, try vm.key(name), name, @field(Get, name), null);
    inline for (.{ "id", "className", "innerHTML" }) |name| try vm.getter(element, try vm.key(name), name, @field(Get, name), @field(Set, name));
    try vm.getter(style, try vm.key("cssText"), "cssText", Get.cssText, Set.cssText);
    try canvas.install(vm, ctx);
}
fn protoOf(vm: *Vm, r: Value, name: []const u8) Error!*Object {
    return (try vm.getName(try vm.getName(r, name), "prototype")).asObj();
}

// ── Arguments ───────────────────────────────────────────────────────────────

fn nodeOr(x: ?*Node) Value {
    return if (x) |n| n.value() else Value.nil;
}
fn need(vm: *Vm, x: Value) Error!*Node {
    return Node.from(x) orelse vm.throw(.TypeError, "Illegal invocation: this is not a node", .{});
}
fn str(vm: *Vm, args: []const Value, i: usize) Error!*String {
    return js.strings.flat(vm, try vm.toFlat(arg(args, i)));
}
fn number(vm: *Vm, args: []const Value, i: usize) Error!f32 {
    return @floatCast(try vm.toNumber(arg(args, i)));
}
fn int(vm: *Vm, args: []const Value, i: usize) Error!i32 {
    return vm.toInt32(arg(args, i));
}
/// A number that is not below 0.
fn positive(vm: *Vm, args: []const Value, i: usize) Error!u32 {
    const x = try vm.toNumber(arg(args, i));
    return if (x >= 1 and x < 4e9) @intFromFloat(x) else 0;
}
/// UTF-8 that lasts until the page's work memory is given back.
pub fn utf8(p: *Page, s: *String) Error![]u8 {
    const f = try js.strings.flat(&p.vm, s);
    const c = f.chars();
    return js.strings.toUtf8(c, p.work.alloc(u8, c.len() * 3) catch return p.vm.outOfMemory());
}
fn argText(vm: *Vm, args: []const Value, i: usize) Error![]u8 {
    return utf8(Page.of(vm), try vm.toFlat(arg(args, i)));
}
fn atom(vm: *Vm, s: *String) Error!*String {
    return js.strings.intern(vm, s);
}
/// Names of attributes and tags of HTML are in small letters.
fn lower(vm: *Vm, s: *String, n: *const Node) Error!*String {
    const c = s.chars();
    if (n.ns == .html) for (0..c.len()) |i| if (c.at(i) < 128 and std.ascii.isUpper(@intCast(c.at(i)))) {
        var b: [200]u8 = undefined;
        if (c.len() > 60) break;
        const t = js.strings.toUtf8(c, &b);
        for (t) |*x| x.* = std.ascii.toLower(x.*);
        return js.strings.atom(vm, t);
    };
    return atom(vm, s);
}
fn numbers(vm: *Vm, l: []const f32) Error!Value {
    const a = try vm.newArray(l.len);
    for (l) |x| try js.object.append(vm, a, Value.num(x));
    return Value.obj(a);
}
fn bytesOf(vm: *Vm, x: Value) Error![]const u8 {
    if (x.as(.typed)) |t| return js.object.typedBytes(t);
    if (x.as(.buffer)) |b| return if (b.d.buffer.data) |d| d[0..b.d.buffer.len] else "";
    if (x.isNullish()) return "";
    return utf8(Page.of(vm), try vm.toFlat(x));
}
fn typed(vm: *Vm, b: []const u8) Error!Value {
    const t = try js.typed.new(vm, .u8, b.len);
    @memcpy(js.object.typedBytes(t), b);
    return Value.obj(t);
}

// ── Nodes ───────────────────────────────────────────────────────────────────

const Get = struct {
    fn parentNode(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).parent);
    }
    fn parentElement(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const x = (try need(vm, this)).parent orelse return Value.nil;
        return if (x.kind == .element) x.value() else Value.nil;
    }
    fn firstChild(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).first);
    }
    fn lastChild(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).last);
    }
    fn nextSibling(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).next);
    }
    fn previousSibling(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).prev);
    }
    fn nodeType(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return Value.int(@intFromEnum((try need(vm, this)).kind));
    }
    fn isConnected(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return Value.boolean((try need(vm, this)).is.connected);
    }
    fn nodeName(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        return switch (n.kind) {
            .element => tagName(vm, this, a),
            .text => vm.key("#text"),
            .comment => vm.key("#comment"),
            .document => vm.key("#document"),
            .fragment => vm.key("#document-fragment"),
            .doctype => vm.key("html"),
        };
    }
    fn tagName(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const n = try need(vm, this);
        const name = n.name orelse return Value.undef;
        if (n.ns != .html) return Value.str(name);
        var b: [200]u8 = undefined;
        const t = js.strings.toUtf8(name.chars().sub(0, @min(60, name.len)), &b);
        for (t) |*c| c.* = std.ascii.toUpper(c.*);
        return vm.key(t);
    }
    fn localName(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return if ((try need(vm, this)).name) |s| Value.str(s) else Value.undef;
    }
    fn nodeValue(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const n = try need(vm, this);
        return if (n.kind == .text or n.kind == .comment) Value.str(n.data.?) else Value.nil;
    }
    fn textContent(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const n = try need(vm, this);
        if (n.kind == .document or n.kind == .doctype) return Value.nil;
        return Value.str(try Page.of(vm).doc.textOf(n));
    }
    fn id(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return Value.str((try need(vm, this)).id orelse vm.empty);
    }
    fn className(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return Value.str((try need(vm, this)).attr("class") orelse vm.empty);
    }
    fn innerHTML(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return Value.str(try Page.of(vm).doc.html(try need(vm, this), false));
    }
    fn firstElementChild(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).firstEl());
    }
    fn lastElementChild(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const l = (try need(vm, this)).last orelse return Value.nil;
        return if (l.kind == .element) l.value() else nodeOr(l.prevEl());
    }
    fn nextElementSibling(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).nextEl());
    }
    fn previousElementSibling(vm: *Vm, this: Value, _: []const Value) Error!Value {
        return nodeOr((try need(vm, this)).prevEl());
    }
    fn childElementCount(vm: *Vm, this: Value, _: []const Value) Error!Value {
        var c = (try need(vm, this)).firstEl();
        var k: u32 = 0;
        while (c) |x| : (c = x.nextEl()) k += 1;
        return Value.count(k);
    }
    fn cssText(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const l = try styleOf(vm, this);
        return Value.str(l.node.?.attr("style") orelse vm.empty);
    }
};
const Set = struct {
    fn textContent(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        const s = if (arg(a, 0).isNullish()) vm.empty else try str(vm, a, 0);
        try Page.of(vm).doc.setText(n, s);
        return Value.undef;
    }
    fn nodeValue(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        if (n.kind == .text or n.kind == .comment) try Page.of(vm).doc.setData(n, if (arg(a, 0).isNil()) vm.empty else try str(vm, a, 0));
        return Value.undef;
    }
    fn id(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return setAttr(vm, try need(vm, this), "id", try str(vm, a, 0));
    }
    fn className(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        const s = try str(vm, a, 0);
        // (often set to what it is)
        if (n.attr("class")) |o| if (o.chars().eql(s.chars())) return Value.undef;
        return setAttr(vm, n, "class", s);
    }
    fn innerHTML(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const s = if (arg(a, 0).isNil()) "" else try argText(vm, a, 0);
        const to = n.holder();
        if (n.isEl(.style) or n.isEl(.script) or n.isEl(.textarea) or n.isEl(.title)) {
            try p.doc.setText(n, try js.strings.utf8(vm, s));
            return Value.undef;
        }
        const f = try p.doc.new(.fragment, null);
        try html.Parser.fragment(&p.doc, s, n, f);
        try p.doc.clear(to);
        try p.doc.append(to, f);
        return Value.undef;
    }
    fn cssText(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const l = try styleOf(vm, this);
        if (l.what != .style) return Value.undef;
        return setAttr(vm, l.node.?, "style", try str(vm, a, 0));
    }
};
fn setAttr(vm: *Vm, n: *Node, name: []const u8, s: *String) Error!Value {
    try Page.of(vm).doc.setAttr(n, try js.strings.atom(vm, name), s);
    return Value.undef;
}
fn childOf(vm: *Vm, x: Value, name: []const u8, n: *const Node) Error!*Node {
    const c = Node.from(x) orelse return vm.throw(.TypeError, "Failed to execute '{s}' on 'Node': parameter 1 is not of type 'Node'.", .{name});
    if (c.contains(n)) return vm.throw(.Error, "Failed to execute '{s}' on 'Node': The new child element contains the parent.", .{name});
    return c;
}
const OfNode = struct {
    pub fn appendChild(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        try Page.of(vm).doc.append(n, try childOf(vm, arg(a, 0), "appendChild", n));
        return arg(a, 0);
    }
    pub fn insertBefore(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        const c = try childOf(vm, arg(a, 0), "insertBefore", n);
        const ref = Node.from(arg(a, 1));
        if (ref) |r| if (r.parent != n) return vm.throw(.Error, "Failed to execute 'insertBefore' on 'Node': The node before which the new node is to be inserted is not a child of this node.", .{});
        try Page.of(vm).doc.insert(n, c, ref);
        return arg(a, 0);
    }
    pub fn removeChild(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        const c = Node.from(arg(a, 0)) orelse return vm.throw(.TypeError, "Failed to execute 'removeChild' on 'Node': parameter 1 is not of type 'Node'.", .{});
        if (c.parent != n) return vm.throw(.Error, "Failed to execute 'removeChild' on 'Node': The node to be removed is not a child of this node.", .{});
        try Page.of(vm).doc.remove(c);
        return arg(a, 0);
    }
    pub fn cloneNode(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return (try Page.of(vm).doc.clone(try need(vm, this), arg(a, 0).truthy())).value();
    }
    pub fn contains(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return Value.boolean((try need(vm, this)).contains(Node.from(arg(a, 0)) orelse return Value.no));
    }
    pub fn querySelector(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        var o: ?*Node = null;
        try selectIn(vm, n, try str(vm, a, 0), &o, null);
        return nodeOr(o);
    }
};
const OfElement = struct {
    pub fn getAttribute(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        return if (n.attrAtom(try lower(vm, try str(vm, a, 0), n))) |s| Value.str(s) else Value.nil;
    }
    pub fn hasAttribute(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        return Value.boolean(n.attrAtom(try lower(vm, try str(vm, a, 0), n)) != null);
    }
    pub fn setAttribute(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        const name = try str(vm, a, 0);
        if (name.len == 0) return vm.throw(.Error, "Failed to execute 'setAttribute' on 'Element': '' is not a valid attribute name.", .{});
        try Page.of(vm).doc.setAttr(n, try lower(vm, name, n), try str(vm, a, 1));
        return Value.undef;
    }
    pub fn removeAttribute(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const n = try need(vm, this);
        try Page.of(vm).doc.removeAttr(n, try lower(vm, try str(vm, a, 0), n));
        return Value.undef;
    }
    pub fn getAttributeNames(vm: *Vm, this: Value, _: []const Value) Error!Value {
        const n = try need(vm, this);
        const o = try vm.newArray(n.n_attrs);
        for (0..n.n_attrs) |i| try js.object.append(vm, o, Value.str(n.attrs.?[i].name));
        return Value.obj(o);
    }
    pub fn matches(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return Value.boolean(try fits(vm, try need(vm, this), try str(vm, a, 0), false) != null);
    }
    pub fn closest(vm: *Vm, this: Value, a: []const Value) Error!Value {
        return nodeOr(try fits(vm, try need(vm, this), try str(vm, a, 0), true));
    }
};

// ── Selectors ───────────────────────────────────────────────────────────────

const Kept = struct { sels: u32, parts: u32, simples: u32, atoms: u32, used: usize };
fn keepSheets(c: *css.Css) Kept {
    return .{ .sels = c.sels.n, .parts = c.parts.n, .simples = c.simples.n, .atoms = c.atoms.n, .used = c.a.used };
}
/// A selector is read behind those of the sheets and forgotten again.
fn dropSheets(c: *css.Css, k: Kept) void {
    c.sels.n = k.sels;
    c.parts.n = k.parts;
    c.simples.n = k.simples;
    c.atoms.n = k.atoms;
}
fn readSelector(vm: *Vm, s: *String) Error![2]u32 {
    const p = Page.of(vm);
    const t = try utf8(p, s);
    return try p.safe(p.cas.sheets.selectors(t, null)) orelse vm.throw(.SyntaxError, "'{s}' is not a valid selector.", .{t[0..@min(t.len, 200)]});
}
fn fits(vm: *Vm, n0: *Node, s: *String, up: bool) Error!?*Node {
    const p = Page.of(vm);
    const mark = p.work.used;
    const k = keepSheets(&p.cas.sheets);
    defer {
        dropSheets(&p.cas.sheets, k);
        p.work.used = mark;
    }
    const l = try readSelector(vm, s);
    var state = p.cas.state;
    state.scope = n0;
    css.begin(100_000_000);
    var n: ?*Node = n0;
    while (n) |x| : (n = x.parent) {
        if (x.kind == .element and p.cas.sheets.matchesAny(l, x, &state)) return x;
        if (!up or css.spent()) break;
    }
    return null;
}
/// The first below n that fits, or all of them.
fn selectIn(vm: *Vm, n: *Node, s: *String, one: *?*Node, all: ?*Object) Error!void {
    const p = Page.of(vm);
    const mark = p.work.used;
    const k = keepSheets(&p.cas.sheets);
    defer {
        dropSheets(&p.cas.sheets, k);
        p.work.used = mark;
    }
    const l = try readSelector(vm, s);
    var state = p.cas.state;
    state.scope = n;
    css.begin(100_000_000);
    var x = n.after(n);
    while (x) |y| : (x = y.after(n)) {
        if (css.spent()) return p.once(.warn, "A selector was too much work; not all of the page was looked at.");
        if (y.kind != .element or !p.cas.sheets.matchesAny(l, y, &state)) continue;
        if (all) |o| try js.object.append(vm, o, y.value()) else {
            one.* = y;
            return;
        }
    }
}
pub fn first(p: *Page, selector: []const u8) ?*Node {
    var n: ?*Node = null;
    selectIn(&p.vm, p.doc.node, (p.vm.str(selector) catch return null).asStr(), &n, null) catch |e| p.fail(e);
    return n;
}
/// Below 0: a comes first.
pub fn order(a: *Node, b: *Node) i32 {
    if (a == b) return 0;
    var da: u32 = 0;
    var db: u32 = 0;
    var x: ?*Node = a;
    while (x) |y| : (x = y.parent) da += 1;
    x = b;
    while (x) |y| : (x = y.parent) db += 1;
    var p = a;
    var q = b;
    while (da > db) : (da -= 1) p = p.parent.?;
    while (db > da) : (db -= 1) q = q.parent.?;
    if (p == q) return if (p == a) -1 else 1;
    while (p.parent != q.parent) {
        p = p.parent orelse return -1;
        q = q.parent orelse return 1;
    }
    const p0 = p;
    const q0 = q;
    // From both at once: it takes as long as they are apart.
    while (true) {
        p = p.next orelse return 1;
        if (p == q0) return -1;
        q = q.next orelse return -1;
        if (q == p0) return 1;
    }
}

// ── Objects that follow the page ────────────────────────────────────────────

pub fn traceObject(vm: *Vm, o: *Object) void {
    if (o.flags.host) return dom.Doc.trace(vm, o);
    if (Live.from(o)) |l| {
        if (l.what == .sound) {
            const m = Page.of(vm).sound orelse return;
            if (m.nodes[l.mode].serial == l.version) m.seen[l.mode] = m.round;
            return;
        }
        vm.markPtr(l.node);
        vm.markPtr(l.items);
        vm.markValue(l.arg);
        return;
    }
    canvas.trace(vm, o);
}
/// camelCase and CSS's names, as CSS writes them.
fn kebab(c: js.value.Chars, b: []u8) ?[]const u8 {
    if (c.len() == 0 or c.len() > 40) return null;
    var n: usize = 0;
    for (0..c.len()) |i| {
        const u = c.at(i);
        if (u > 127) return null;
        const x: u8 = @intCast(u);
        if (std.ascii.isUpper(x)) {
            b[n] = '-';
            n += 1;
        }
        b[n] = std.ascii.toLower(x);
        n += 1;
    }
    const s = b[0..n];
    if (std.mem.startsWith(u8, s, "webkit-")) {
        std.mem.copyBackwards(u8, b[1 .. n + 1], s);
        b[0] = '-';
        return b[0 .. n + 1];
    }
    if (std.mem.eql(u8, s, "css-float")) return "float";
    return s;
}
fn items(vm: *Vm, l: *Live) Error!*Object {
    const p = Page.of(vm);
    if (l.items) |o| if (l.mode == 6 or l.version == p.doc.version) return o;
    const o = try vm.newArray(0);
    l.items = o;
    l.version = p.doc.version;
    const n = l.node.?;
    if (l.mode < 2) {
        var c = n.first;
        while (c) |x| : (c = x.next) if (l.mode == 0 or x.kind == .element) try js.object.append(vm, o, x.value());
        return o;
    }
    const top = if (l.mode == 5) p.topOf(n) else n;
    var names: [16]*String = undefined;
    var k: usize = 0;
    const every = l.mode == 2 and l.arg.asStr().chars().is("*");
    if (l.mode == 3) {
        const c = l.arg.asStr().chars();
        var i: usize = 0;
        while (i < c.len() and k < names.len) {
            while (i < c.len() and dom.isBlank(c.at(i))) i += 1;
            const from = i;
            while (i < c.len() and !dom.isBlank(c.at(i))) i += 1;
            if (i > from) {
                names[k] = try js.strings.internChars(vm, c.sub(from, i), null);
                k += 1;
            }
        }
        if (k == 0) return o;
    }
    var x = top.after(top);
    while (x) |y| : (x = y.after(top)) if (y.kind == .element) {
        const ok = switch (l.mode) {
            2 => every or y.name.? == l.arg.asStr(),
            3 => all: {
                for (names[0..k]) |w| {
                    for (y.classList()) |z| if (z == w) break else {};
                    const has_it = for (y.classList()) |z| {
                        if (z == w) break true;
                    } else false;
                    if (!has_it) break :all false;
                }
                break :all true;
            },
            4 => y.isEl(.option),
            else => ((css.isField(y) and !(y.isEl(.input) and forms.typeOf(y) == .image)) or y.isEl(.output) or y.isEl(.fieldset)) and forms.formOf(y) == n,
        };
        if (ok) try js.object.append(vm, o, y.value());
    };
    return o;
}
fn byName(vm: *Vm, l: *Object, c: js.value.Chars) Error!?Value {
    for (0..l.d.array.used) |i| {
        const n = Node.from(js.object.itemsOf(l)[i]) orelse continue;
        if (n.id) |x| if (x.chars().eql(c)) return n.value();
        if (n.attr("name")) |x| if (x.chars().eql(c)) return n.value();
    }
    _ = vm;
    return null;
}
pub fn get(vm: *Vm, o: *Object, key: Value) Error!?Value {
    const p = Page.of(vm);
    if (o.flags.host) {
        // The fields of a form are found under their names.
        if (!key.isString()) return null;
        const n: *Node = @ptrCast(@alignCast(o));
        // (the place of a page is never something else)
        if (n.kind == .document) return if (key.asStr().chars().is("location")) null else findNamed(vm, key, 2);
        const c = key.asStr().chars();
        var x: ?*Node = n.after(n);
        var one: ?*Node = null;
        while (x) |y| : (x = y.after(n)) if (css.isField(y)) {
            if ((if (y.id) |i| i.chars().eql(c) else false) or (if (y.attr("name")) |i| i.chars().eql(c) else false)) {
                // Several of one name are a list of their own.
                if (one != null) return try vm.invoke(try vm.getName(Value.obj(o), "elements"), "namedItem", &.{key});
                one = y;
            }
        };
        return if (one) |y| y.value() else null;
    }
    const l = Live.from(o) orelse return null;
    var b: [100]u8 = undefined;
    switch (l.what) {
        .list => {
            const a = try items(vm, l);
            if (key.isInt()) return if (key.asInt() < a.d.array.used) js.object.itemsOf(a)[@intCast(key.asInt())] else null;
            if (key.eql(Value.str(vm.a.length))) return Value.count(a.d.array.used);
            if (!key.isString() or l.mode == 0 or l.mode == 6 or key.asStr().len == 0) return null;
            // (what lists can do has these names)
            if (js.object.find(l.obj.proto.?, key) != null) return null;
            return byName(vm, a, key.asStr().chars());
        },
        .data => {
            if (!key.isString()) return null;
            var d: [120]u8 = undefined;
            return if (l.node.?.attr(dataName(key.asStr().chars(), &b, &d) orelse return null)) |s| Value.str(s) else null;
        },
        .style, .computed => {
            if (!key.isString()) {
                if (key.isInt()) {
                    const n = try names_(vm, l);
                    return if (key.asInt() < n.d.array.used) js.object.itemsOf(n)[@intCast(key.asInt())] else null;
                }
                return null;
            }
            const name = kebab(key.asStr().chars(), &b) orelse return null;
            if (props.propOf(name) == null) return null;
            const mark = p.work.used;
            defer p.work.used = mark;
            return Value.str(try js.strings.utf8(vm, try valueOf(vm, l, name)));
        },
        .sound => return null,
        .names => {
            const x = try findNamed(vm, key, 1) orelse return null;
            return if (try js.object.has(vm, o.proto orelse return x, key)) null else x;
        },
    }
}
fn dataName(c: js.value.Chars, b: []u8, d: []u8) ?[]const u8 {
    if (c.len() > 40) return null;
    var n: usize = 0;
    for (0..c.len()) |i| {
        const u = c.at(i);
        if (u > 127) return null;
        if (std.ascii.isUpper(@intCast(u))) {
            b[n] = '-';
            n += 1;
        }
        b[n] = std.ascii.toLower(@intCast(u));
        n += 1;
    }
    return std.fmt.bufPrint(d, "data-{s}", .{b[0..n]}) catch null;
}
pub fn put(vm: *Vm, o: *Object, key: Value, x: Value) Error!bool {
    // (nothing of a script's own takes the place of a named field or picture)
    if (o.flags.host) return key.isString() and !try js.object.has(vm, o.proto orelse return false, key) and try get(vm, o, key) != null;
    const l = Live.from(o) orelse return false;
    if (!key.isString()) return false;
    var b: [100]u8 = undefined;
    const p = Page.of(vm);
    const mark = p.work.used;
    defer p.work.used = mark;
    switch (l.what) {
        .style => {
            const name = kebab(key.asStr().chars(), &b) orelse return false;
            if (props.propOf(name) == null) return false;
            try write(vm, l.node.?, name, if (x.isNullish()) "" else try utf8(p, try vm.toFlat(x)), false);
            return true;
        },
        .computed => return vm.throw(.Error, "These styles are computed, and therefore the '{s}' property is read-only.", .{vm.keyText(key, &b)}),
        .data => {
            var d: [120]u8 = undefined;
            const name = dataName(key.asStr().chars(), &b, &d) orelse return false;
            _ = try setAttr(vm, l.node.?, name, try js.strings.flat(vm, try vm.toFlat(x)));
            return true;
        },
        .list, .sound, .names => return false,
    }
}
pub fn delete(vm: *Vm, o: *Object, key: Value) Error!bool {
    const l = Live.from(o) orelse return false;
    if (l.what != .data or !key.isString()) return false;
    var b: [100]u8 = undefined;
    var d: [120]u8 = undefined;
    const name = dataName(key.asStr().chars(), &b, &d) orelse return false;
    try Page.of(vm).doc.removeAttr(l.node.?, try js.strings.atom(vm, name));
    return true;
}
pub fn keys(vm: *Vm, o: *Object, out: *Object) Error!void {
    const l = Live.from(o) orelse return;
    switch (l.what) {
        .list => for (0..(try items(vm, l)).d.array.used) |i| try js.object.append(vm, out, Value.str(try vm.toFlat(Value.count(i)))),
        .data => {
            const n = l.node.?;
            for (0..n.n_attrs) |i| {
                var b: [300]u8 = undefined;
                const s = n.attrs.?[i].name;
                if (s.len > 90) continue;
                const t = js.strings.toUtf8(s.chars(), &b);
                if (!std.mem.startsWith(u8, t, "data-")) continue;
                var w: usize = 0;
                var up = false;
                for (t[5..]) |c| {
                    if (c == '-') {
                        up = true;
                        continue;
                    }
                    b[w] = if (up) std.ascii.toUpper(c) else c;
                    w += 1;
                    up = false;
                }
                try js.object.append(vm, out, try vm.key(b[0..w]));
            }
        },
        .style, .computed, .sound, .names => {},
    }
}

// Styles

fn styleOf(vm: *Vm, this: Value) Error!*Live {
    if (this.object()) |o| if (Live.from(o)) |l| if (l.what == .style or l.what == .computed) return l;
    return vm.throw(.TypeError, "Illegal invocation: this is not a style", .{});
}
fn sameName(a: []const u8, b: []const u8) bool {
    if (std.mem.startsWith(u8, a, "--") or std.mem.startsWith(u8, b, "--")) return std.mem.eql(u8, a, b);
    if (css.is(a, b)) return true;
    const p = props.propOf(a) orelse return false;
    return props.propOf(b) == p;
}
/// The parts of a shorthand, theirs too.
fn covers(p: props.Prop, q: props.Prop) bool {
    for (props.infos[@intFromEnum(p)].sub) |x| if (x == q or covers(x, q)) return true;
    return false;
}
fn valueOf(vm: *Vm, l: *Live, name: []const u8) Error![]const u8 {
    const p = Page.of(vm);
    if (l.what == .computed) return shown.value(p, l.node.?, l.arg.asStr(), name);
    const s = l.node.?.attr("style") orelse return "";
    var d = css.Decls{ .s = try utf8(p, s) };
    var out: []const u8 = "";
    const want = props.propOf(name);
    while (d.next()) |r| {
        if (sameName(r.name, name)) out = r.value else if (want) |w| if (props.propOf(r.name)) |q| if (covers(q, w)) {
            out = shown.part(p, r, w) orelse out;
        };
    }
    return out;
}
fn write(vm: *Vm, n: *Node, name: []const u8, value: []const u8, important: bool) Error!void {
    const p = Page.of(vm);
    const own = std.mem.startsWith(u8, name, "--");
    const x = css.trim(value);
    const old = if (n.attr("style")) |s| try utf8(p, s) else "";
    if (x.len > 0 and !own) {
        // A value that means nothing changes nothing.
        const d = css.toDecl(.{ .name = name, .value = x, .important = false }) orelse return;
        if (std.mem.indexOf(u8, x, "!important") != null) return;
        if (!st.understood(d)) return;
    }
    const o = p.work.alloc(u8, old.len * 2 + name.len + x.len + 40) catch return vm.outOfMemory();
    var w: usize = 0;
    const prop = if (own) null else props.propOf(name);
    var it = css.Decls{ .s = old };
    while (it.next()) |r| {
        if (sameName(r.name, name)) continue;
        if (prop) |q| if (props.propOf(r.name)) |z| if (covers(q, z)) continue;
        w += (std.fmt.bufPrint(o[w..], "{s}: {s}{s}; ", .{ r.name, r.value, if (r.important) " !important" else "" }) catch return).len;
    }
    if (x.len > 0) w += (std.fmt.bufPrint(o[w..], "{s}: {s}{s}; ", .{ name, x, if (important) " !important" else "" }) catch return).len;
    if (w > 0) w -= 1;
    if (std.mem.eql(u8, o[0..w], old)) return;
    _ = try setAttr(vm, n, "style", try js.strings.utf8(vm, o[0..w]));
}
fn names_(vm: *Vm, l: *Live) Error!*Object {
    const o = try vm.newArray(0);
    if (l.what == .computed) {
        for (props.infos) |i| if (i.p != .custom and i.sub.len == 0 and i.f.len > 0) try js.object.append(vm, o, try vm.key(props.nameOf(i.p)));
        return o;
    }
    const p = Page.of(vm);
    const mark = p.work.used;
    defer p.work.used = mark;
    var d = css.Decls{ .s = if (l.node.?.attr("style")) |s| try utf8(p, s) else "" };
    while (d.next()) |r| try js.object.append(vm, o, try vm.str(r.name));
    return o;
}
const OfStyle = struct {
    pub fn setProperty(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const l = try styleOf(vm, this);
        if (l.what != .style) return Value.undef;
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const name = css.trim(try argText(vm, a, 0));
        if (!std.mem.startsWith(u8, name, "--") and props.propOf(name) == null) return Value.undef;
        try write(vm, l.node.?, name, if (arg(a, 1).isNil()) "" else try argText(vm, a, 1), arg(a, 2).truthy());
        return Value.undef;
    }
    pub fn getPropertyValue(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const l = try styleOf(vm, this);
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.str(try js.strings.utf8(vm, try valueOf(vm, l, css.trim(try argText(vm, a, 0)))));
    }
    pub fn getPropertyPriority(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const l = try styleOf(vm, this);
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const name = css.trim(try argText(vm, a, 0));
        var important = false;
        if (l.what == .style) if (l.node.?.attr("style")) |s| {
            var d = css.Decls{ .s = try utf8(p, s) };
            while (d.next()) |r| if (sameName(r.name, name)) {
                important = r.important;
            };
        };
        return vm.key(if (important) "important" else "");
    }
    pub fn removeProperty(vm: *Vm, this: Value, a: []const Value) Error!Value {
        const l = try styleOf(vm, this);
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const name = css.trim(try argText(vm, a, 0));
        const old = try js.strings.utf8(vm, try valueOf(vm, l, name));
        if (l.what == .style) try write(vm, l.node.?, name, "", false);
        return Value.str(old);
    }
};

// ── Places ──────────────────────────────────────────────────────────────────

/// Where a caret at a spot stands in the window.
pub fn spotRect(p: *Page, s: page.Spot) ?Rect {
    var out: [1]Rect = undefined;
    const n = s.n orelse return null;
    if (n.kind != .text) return p.rectOf(n);
    return if (textRects(p, n, s.at, s.at, &out).len > 0) out[0] else null;
}
/// The places of a piece of a text, one for each line.
fn textRects(p: *Page, n: *Node, from: u32, to: u32, out: []Rect) []Rect {
    const b = boxes.of(n) orelse return out[0..0];
    var u: ?*boxes.Box = b.parent;
    while (u) |x| : (u = x.parent) if (x.lined and x.para != null) break;
    const h = u orelse return out[0..0];
    const q = h.para.?;
    var k: usize = 0;
    for (q.runs) |r| {
        if (r.kind != .text or r.box != b) continue;
        for (q.lines, 0..) |l, i| {
            const a = @max(l.from, r.from);
            const z = @min(l.to, r.to);
            if (a > z) continue;
            var lo: ?u32 = null;
            var hi: u32 = a;
            for (a..z) |c| {
                const src = q.chars[c].src;
                if (src >= from and (src < to or from == to)) {
                    if (lo == null) lo = @intCast(c);
                    hi = @intCast(c + 1);
                    if (from == to) break;
                }
            }
            if (lo == null and from == to and i + 1 == q.lines.len and z > a) lo = z;
            const c0 = lo orelse continue;
            const x0 = q.caretX(i, c0);
            const x1 = if (from == to) x0 else q.caretX(i, hi);
            if (k == out.len) return out;
            out[k] = p.moved(h, .{ .x = h.ax + @min(x0, x1), .y = h.ay + l.y, .w = @abs(x1 - x0), .h = l.h });
            k += 1;
            if (from == to) return out[0..k];
        }
    }
    return out[0..k];
}
fn rangeRects(p: *Page, a: page.Spot, z: page.Spot, out: []Rect) []Rect {
    var k: usize = 0;
    const from = a.n orelse return out[0..0];
    const to = z.n orelse return out[0..0];
    // Places in elements count children.
    var n: ?*Node = if (from.kind == .text) from else childAt(from, a.at) orelse from.past(p.topOf(from));
    const end: ?*Node = if (to.kind == .text) null else childAt(to, z.at) orelse to.past(p.topOf(to));
    while (n) |x| : (n = x.after(p.topOf(x))) {
        if (x == end) break;
        if (x.kind == .text) k += textRects(p, x, if (x == from) a.at else 0, if (x == to) z.at else std.math.maxInt(u32), out[k..]).len else if (x.kind == .element and x.first == null and k < out.len) if (p.rectOf(x)) |r| {
            out[k] = r;
            k += 1;
        };
        if (x == to) break;
    }
    return out[0..k];
}
fn childAt(n: *Node, i: u32) ?*Node {
    var c = n.first;
    var k: u32 = 0;
    while (c) |x| : (c = x.next) {
        if (k == i) return x;
        k += 1;
    }
    return null;
}
fn offsetParentOf(p: *Page, n: *Node) ?*Node {
    const s = cascade.Cascade.of(n) orelse return null;
    if (n.isEl(.body) or n.isEl(.html) or s.position == .fixed or boxes.of(n) == null) return null;
    var x = n.parent;
    while (x) |y| : (x = y.parent) {
        if (y.kind != .element) return null;
        if (y.isEl(.body)) return y;
        const t = cascade.Cascade.of(y) orelse continue;
        if (t.position != .static or t.holdsAbsolute()) return y;
        if (s.position == .static and (y.isEl(.td) or y.isEl(.th) or y.isEl(.table))) return y;
    }
    _ = p;
    return null;
}
fn geo(p: *Page, n: *Node, what: i32) f32 {
    const window = n.isEl(.html) or (n.isEl(.body) and p.doc.quirks);
    const r0 = p.root;
    if (window) switch (what) {
        6, 12 => return p.opt.w,
        7, 13 => return p.opt.h,
        8 => return p.scroll[1],
        9 => return p.scroll[0],
        10 => return @max(p.opt.w, if (r0) |r| @round(r.sw) else 0),
        11 => return @max(p.opt.h, if (r0) |r| @round(r.sh) else 0),
        else => {},
    };
    const b = boxes.of(n) orelse return 0;
    const inl = b.kind == .inline_;
    switch (what) {
        0, 1 => {
            const at = p.placeOf(n);
            const u = offsetParentOf(p, n) orelse return @round(if (what == 0) at.x + p.scroll[0] else at.y + p.scroll[1]);
            const q = boxes.of(u) orelse return 0;
            const c = p.placeOf(u);
            const body = u.isEl(.body) and q.style.position == .static;
            const sx = if (q.style.clips() and !p.isWindow(u)) u.scroll_x else 0;
            const sy = if (q.style.clips() and !p.isWindow(u)) u.scroll_y else 0;
            if (body) return @round(if (what == 0) at.x + p.scroll[0] else at.y + p.scroll[1]);
            return @round(if (what == 0) at.x - c.x - q.b[3] + sx else at.y - c.y - q.b[0] + sy);
        },
        2 => return @round(if (inl) p.placeOf(n).w else b.w),
        3 => return @round(if (inl) p.placeOf(n).h else b.h),
        4 => return if (inl) 0 else @round(b.b[0]),
        5 => return if (inl) 0 else @round(b.b[3]),
        6 => return if (inl) 0 else @round(b.w - b.b[1] - b.b[3]),
        7 => return if (inl) 0 else @round(b.h - b.b[0] - b.b[2]),
        8 => return if (p.isWindow(n)) 0 else n.scroll_y,
        9 => return if (p.isWindow(n)) 0 else n.scroll_x,
        10 => return if (inl) 0 else @round(@max(b.sw, b.w - b.b[1] - b.b[3])),
        11 => return if (inl) 0 else @round(@max(b.sh, b.h - b.b[0] - b.b[2])),
        12 => return if (inl) 0 else b.innerW(),
        13 => return if (inl) 0 else b.innerH(),
        14 => return b.p[3],
        15 => return b.p[0],
        else => return 0,
    }
}

// ── Functions the page hangs on things ──────────────────────────────────────

/// A picture that was there already tells so a little later.
pub fn imageThere(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const n = Node.from(vm.callee.d.native.data) orelse return Value.undef;
    const m: *page.Media = @ptrCast(@alignCast(n.extra orelse return Value.undef));
    Page.of(vm).simple(n, if (m.state == .ready) "load" else "error", false);
    return Value.undef;
}
/// A module that import() asked for has run.
pub fn moduleFailed(vm: *Vm, _: Value, a: []const Value) Error!Value {
    Page.of(vm).report(arg(a, 0));
    return Value.undef;
}
pub fn imported(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const d = &vm.callee.d.native;
    const f = d.data2;
    return vm.call(f, Value.undef, &.{try js.module.namespace(vm, d.data.asObj())});
}

/// `$`
const Do = struct {
    /// The part of web.js that is about sound.
    pub fn soundPart(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return vm.evaluate(@embedFile("sound.js"), "sound.js", 1, .eval);
    }
    /// Node, Element, CSSStyleDeclaration and the canvas get their own part.
    pub fn base(vm: *Vm, _: Value, a: []const Value) Error!Value {
        try onPrototypes(vm, arg(a, 0).asObj(), arg(a, 1).asObj(), arg(a, 2).asObj(), arg(a, 3).asObj());
        return Value.undef;
    }
    pub fn say(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        p.say(@enumFromInt(std.math.clamp(try int(vm, a, 0), 0, 4)), try argText(vm, a, 1));
        return Value.undef;
    }
    pub fn report(vm: *Vm, _: Value, a: []const Value) Error!Value {
        Page.of(vm).report(arg(a, 0));
        return Value.undef;
    }
    pub fn attr(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = Node.from(arg(a, 0)) orelse return Value.nil;
        return if (n.attrAtom(try atom(vm, try str(vm, a, 1)))) |s| Value.str(s) else Value.nil;
    }
    /// The function that the text of an on… attribute means.
    pub fn handler(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const s = if (p.mute()) "" else try argText(vm, a, 0);
        const b = p.work.alloc(u8, s.len + 200) catch return vm.outOfMemory();
        return vm.evaluate(std.fmt.bufPrint(b, "(function () {{ with (arguments[0]) with (arguments[1]) with (arguments[2]) return function on(event{s}) {{\n{s}\n}} }})", .{ if (std.mem.eql(u8, try argText(vm, a, 1), "error")) ", source, lineno, colno, error" else "", s }) catch unreachable, p.url, 1, .eval);
    }
    pub fn eval(vm: *Vm, _: Value, a: []const Value) Error!Value {
        if (Page.of(vm).mute()) return Value.undef;
        return js.builtins.runText(vm, try str(vm, a, 0), "eval");
    }
    pub fn tag(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = Node.from(arg(a, 0)) orelse return vm.key("");
        return if (n.name) |s| Value.str(s) else vm.key("");
    }
    pub fn ns(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.int(@intFromEnum((try need(vm, arg(a, 0))).ns));
    }
    /// The element that a shadow tree belongs to.
    pub fn host(_: *Vm, _: Value, a: []const Value) Error!Value {
        const n = Node.from(arg(a, 0)) orelse return Value.nil;
        return if (n.kind == .fragment and n.is.shadow) nodeOr(n.content) else Value.nil;
    }
    pub fn shadow(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        if (!arg(a, 1).truthy() or n.shade != null) return nodeOr(n.shade);
        return (try Page.of(vm).doc.attachShade(n)).value();
    }
    /// Where an event goes next: the slot, the parent or the host.
    pub fn above(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        return nodeOr(n.slotOf() orelse if (n.is.shadow) n.content else n.parent);
    }
    /// Asks for a family of fonts; how many fonts are not there yet.
    pub fn fonts(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        p.flush() catch |e| p.fail(e);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.int(@intCast(p.fontsBusy(css.unquote(css.trim(try argText(vm, a, 0))))));
    }
    /// The slot that shows a node.
    pub fn slotOf(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return nodeOr((try need(vm, arg(a, 0))).slotOf());
    }
    /// Sheets of a shadow root that are no elements.
    pub fn adopt(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        n.data = try str(vm, a, 1);
        const d = &Page.of(vm).doc;
        d.sheets_dirty = true;
        d.soil(.style);
        return Value.undef;
    }
    pub fn focus(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        p.focus(Node.from(arg(a, 0)), false, arg(a, 1).truthy());
        return Value.undef;
    }
    pub fn focused(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return nodeOr(Page.of(vm).cas.state.focus);
    }
    pub fn hasFocus(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return Value.boolean(Page.of(vm).has_focus);
    }
    pub fn canFocus(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean(Page.canFocus(try need(vm, arg(a, 0))));
    }
    pub fn fixed(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const l = try live(vm, arg(a, 0).asObj(), .list, null, 6, Value.undef);
        Live.from(l.asObj()).?.items = arg(a, 1).as(.array) orelse try vm.newArray(0);
        return l;
    }
    pub fn list(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 1));
        const mode: u32 = @intCast(try int(vm, a, 2));
        var name = try str(vm, a, 3);
        if (mode == 2) name = try lower(vm, name, n);
        return live(vm, arg(a, 0).asObj(), .list, n, mode, Value.str(name));
    }
    pub fn rect(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        try p.flush();
        const r = (if (n.ns == .svg and n.tag != .svg) drawing.rectOf(p, n) else p.rectOf(n)) orelse Rect{};
        return numbers(vm, &.{ r.x, r.y, r.w, r.h });
    }
    pub fn rects(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        try p.flush();
        const o = try vm.newArray(4);
        const b = boxes.of(n) orelse {
            if (n.ns == .svg and n.tag != .svg) if (drawing.rectOf(p, n)) |r| return numbers(vm, &.{ r.x, r.y, r.w, r.h });
            return Value.obj(o);
        };
        if (b.kind == .inline_) if (b.up) |u| if (u.para) |q| {
            for (q.pieces) |z| if (z.box == b) {
                const r = p.moved(b, .{ .x = u.ax + z.x + b.ax, .y = u.ay + z.y + b.ay, .w = z.w, .h = z.h });
                for ([_]f32{ r.x, r.y, r.w, r.h }) |x| try js.object.append(vm, o, Value.num(x));
            };
            return Value.obj(o);
        };
        const r = p.rectOf(n) orelse return Value.obj(o);
        return numbers(vm, &.{ r.x, r.y, r.w, r.h });
    }
    pub fn geo(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        const what = try int(vm, a, 1);
        // (where it is scrolled to is known without a layout)
        if (what != 8 and what != 9) try p.flush();
        return Value.num(bindGeo(p, n, what));
    }
    pub fn text(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return (try Page.of(vm).doc.text(try str(vm, a, 0))).value();
    }
    pub fn comment(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try Page.of(vm).doc.new(.comment, null);
        n.data = try str(vm, a, 0);
        return n.value();
    }
    pub fn fragment(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return (try Page.of(vm).doc.new(.fragment, null)).value();
    }
    pub fn main(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return Page.of(vm).doc.node.value();
    }
    pub fn document(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return (try Page.of(vm).doc.new(.document, null)).value();
    }
    pub fn element(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const name = try argText(vm, a, 0);
        const how: dom.Namespace = @enumFromInt(std.math.clamp(try int(vm, a, 1), 0, 2));
        if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] > 127) or std.mem.indexOfAny(u8, name, " <>/=\"'") != null) return vm.throw(.Error, "Failed to execute 'createElement' on 'Document': The tag name provided ('{s}') is not a valid name.", .{name[0..@min(name.len, 100)]});
        if (how == .html) for (name) |*c| {
            c.* = std.ascii.toLower(c.*);
        };
        const n = try p.doc.element(name, how);
        return n.value();
    }
    pub fn parse(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const f = try p.doc.new(.fragment, null);
        try html.Parser.fragment(&p.doc, try argText(vm, a, 1), try need(vm, arg(a, 0)), f);
        return f.value();
    }
    /// A whole document's text into a document.
    pub fn whole(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const n = try need(vm, arg(a, 0));
        var q = html.Parser.init(&p.doc, try argText(vm, a, 1));
        q.root = n;
        while (try q.go()) |s| if (n == p.doc.node) try p.takeScript(s, false);
        return Value.undef;
    }
    pub fn outer(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.str(try Page.of(vm).doc.html(try need(vm, arg(a, 0)), true));
    }
    pub fn content(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return nodeOr((try need(vm, arg(a, 0))).content);
    }
    pub fn first(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        const t = dom.tagOf(try argText(vm, a, 1));
        var x: ?*Node = n;
        while (x) |y| : (x = y.after(n)) if (y.isEl(t)) return y.value();
        return Value.nil;
    }
    pub fn byId(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return nodeOr(dom.Doc.byId(try need(vm, arg(a, 0)), try atom(vm, try str(vm, a, 1))));
    }
    pub fn all(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const o = try vm.newArray(0);
        var one: ?*Node = null;
        try selectIn(vm, try need(vm, arg(a, 0)), try str(vm, a, 1), &one, o);
        return Value.obj(o);
    }
    pub fn order(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.int(bindOrder(try need(vm, arg(a, 0)), try need(vm, arg(a, 1))));
    }
    pub fn hasClass(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        const c = try atom(vm, try str(vm, a, 1));
        for (n.classList()) |x| if (x == c) return Value.yes;
        return Value.no;
    }

    // Addresses

    pub fn join(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const in = try argText(vm, a, 0);
        const b = if (arg(a, 1).isNullish() or arg(a, 1).asStr().len == 0) p.base else try argText(vm, a, 1);
        return if (url_mod.join(p.work.alloc(u8, (in.len + b.len) * 3 + 100) catch return vm.outOfMemory(), in, b)) |u| vm.str(u) else Value.nil;
    }
    pub fn cut(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const s = try argText(vm, a, 0);
        const u = url_mod.cut(s) orelse return Value.nil;
        const o = try vm.newObject();
        inline for (.{ "protocol", "username", "password", "hostname", "port", "pathname", "search", "hash" }) |f| try vm.setName(o, f, try vm.str(@field(u, f)));
        try vm.setName(o, "host", try vm.str(s[u.host_from..u.host_end]));
        const b = p.work.alloc(u8, s.len + 4) catch return vm.outOfMemory();
        // (what was made by a page has the origin of that page)
        const whose = if (std.mem.startsWith(u8, s, "blob:")) s[5..] else s;
        const from = url_mod.cut(whose) orelse u;
        const web = for ([_][]const u8{ "http:", "https:", "ws:", "wss:", "ftp:" }) |x| {
            if (std.mem.eql(u8, from.protocol, x)) break true;
        } else false;
        try vm.setName(o, "origin", try vm.str(if (web) std.fmt.bufPrint(b, "{s}//{s}", .{ from.protocol, whose[from.host_from..from.host_end] }) catch "" else "null"));
        return Value.obj(o);
    }
    pub fn url(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return vm.str(Page.of(vm).url);
    }
    pub fn setUrl(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const same = p.base.ptr == p.url.ptr;
        p.url = p.mem.dupe(try argText(vm, a, 0)) catch return vm.outOfMemory();
        if (same) p.base = p.url;
        return Value.undef;
    }
    pub fn go(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        // The page that comes next may be of the same site.
        p.keepStored(.now);
        p.out.go(p.out.ctx, try argText(vm, a, 0), @enumFromInt(std.math.clamp(try int(vm, a, 1), 0, 4)), try bytesOf(vm, arg(a, 2)));
        return Value.undef;
    }
    /// The part of the page that # names.
    pub fn target(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const s = try atom(vm, try str(vm, a, 0));
        p.cas.state.target = if (s.len > 0) s else null;
        p.doc.soil(.style);
        if (dom.Doc.byId(p.doc.node, s)) |n| p.into(n, .{ 3, 0 }, false) else if (s.len == 0 or s.chars().is("top")) p.scrollTo(null, 0, 0, false);
        return Value.undef;
    }
    pub fn scroll(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.num(Page.of(vm).scroll[@intCast(try int(vm, a, 0) & 1)]);
    }
    pub fn scrollTo(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const x: ?f32 = if (arg(a, 1).isUndef()) null else finite(try number(vm, a, 1));
        const y: ?f32 = if (arg(a, 2).isUndef()) null else finite(try number(vm, a, 2));
        p.scrollTo(Node.from(arg(a, 0)), x, y, arg(a, 3).truthy());
        return Value.undef;
    }
    pub fn into(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const how = struct {
            fn f(s: *String) u8 {
                const c = s.chars();
                return if (c.is("start")) 0 else if (c.is("center")) 1 else if (c.is("end")) 2 else 3;
            }
        }.f;
        p.into(try need(vm, arg(a, 0)), .{ how(try str(vm, a, 2)), how(try str(vm, a, 1)) }, arg(a, 3).truthy());
        return Value.undef;
    }
    pub fn capture(vm: *Vm, _: Value, a: []const Value) Error!Value {
        Page.of(vm).capture = Node.from(arg(a, 0));
        return Value.undef;
    }
    pub fn captured(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return nodeOr(Page.of(vm).capture);
    }

    // Forms

    pub fn form(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return nodeOr(forms.formOf(try need(vm, arg(a, 0))));
    }
    pub fn problem(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return vm.key(if (forms.problem(try need(vm, arg(a, 0)))) |x| @tagName(x) else "");
    }
    pub fn message(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        var b: [200]u8 = undefined;
        return vm.str(forms.message(n, forms.problem(n) orelse return vm.key(""), &b));
    }
    pub fn refuse(vm: *Vm, _: Value, a: []const Value) Error!Value {
        (try need(vm, arg(a, 0))).is.refused = arg(a, 1).truthy();
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    pub fn mismatch(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        if (n.is.mismatch == arg(a, 1).truthy()) return Value.undef;
        n.is.mismatch = !n.is.mismatch;
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    pub fn bubble(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        p.showBubble(try need(vm, arg(a, 0)), try argText(vm, a, 1));
        return Value.undef;
    }
    pub fn @"type"(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        if (n.isEl(.input)) return vm.key(@tagName(forms.typeOf(n)));
        if (n.isEl(.button)) return vm.key(if (n.attrIs("type", "button")) "button" else if (n.attrIs("type", "reset")) "reset" else "submit");
        if (n.isEl(.select)) return vm.key(if (n.has("multiple")) "select-multiple" else "select-one");
        return if (n.name) |s| Value.str(s) else vm.key("");
    }
    pub fn value(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.str(try forms.value(&Page.of(vm).doc, try need(vm, arg(a, 0))));
    }
    pub fn setValue(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        var s = try str(vm, a, 1);
        if (n.isEl(.select)) {
            var it = forms.options(n);
            var o: ?*Node = null;
            while (it.next()) |x| if ((try forms.value(&p.doc, x)).chars().eql(s.chars())) {
                o = x;
                break;
            };
            Page.setChosen(n, o);
            p.doc.soil(.style);
            return Value.undef;
        }
        if (n.isEl(.input)) switch (forms.typeOf(n)) {
            .checkbox, .radio, .button, .submit, .reset, .hidden, .image => return setAttr(vm, n, "value", s),
            .file => {
                if (s.len == 0) n.data = null;
                return Value.undef;
            },
            .number => if (s.len > 0 and forms.num(s) == null) {
                s = vm.empty;
            },
            else => {},
        };
        const same = n.is.dirty_value and n.data != null and n.data.?.chars().eql(s.chars());
        n.is.dirty_value = true;
        if (same) return Value.undef;
        n.data = s;
        n.sel_start = s.len;
        n.sel_end = s.len;
        p.was = if (p.cas.state.focus == n) Value.str(s) else p.was;
        p.doc.soil(.style);
        return Value.undef;
    }
    pub fn checked(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean((try need(vm, arg(a, 0))).is.checked);
    }
    pub fn setChecked(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        const on = arg(a, 1).truthy();
        n.is.dirty_checked = true;
        p.doc.soil(.style);
        if (on and forms.typeOf(n) == .radio) if (n.attr("name")) |name| if (name.len > 0) {
            const f = forms.formOf(n);
            const t = p.topOf(n);
            var x: ?*Node = t;
            while (x) |y| : (x = y.after(t)) if (y.isEl(.input) and y != n and y.is.checked and forms.typeOf(y) == .radio and forms.formOf(y) == f) if (y.attr("name")) |m| if (m.chars().eql(name.chars())) {
                y.is.checked = false;
                y.is.dirty_checked = true;
            };
        };
        n.is.checked = on;
        return Value.undef;
    }
    pub fn mixed(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean((try need(vm, arg(a, 0))).is.mixed);
    }
    pub fn setMixed(vm: *Vm, _: Value, a: []const Value) Error!Value {
        (try need(vm, arg(a, 0))).is.mixed = arg(a, 1).truthy();
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    pub fn selected(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean((try need(vm, arg(a, 0))).is.selected);
    }
    pub fn select(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        const s = n.up(.select);
        if (s) |x| if (!x.has("multiple")) {
            Page.setChosen(x, if (arg(a, 1).truthy()) n else null);
            if (!arg(a, 1).truthy()) x.is.dirty_value = false;
            Page.of(vm).doc.soil(.style);
            return Value.undef;
        };
        n.is.selected = arg(a, 1).truthy();
        n.is.dirty_checked = true;
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    pub fn chosen(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        const o = forms.chosen(n) orelse return Value.int(-1);
        var it = forms.options(n);
        var i: i32 = 0;
        while (it.next()) |x| : (i += 1) if (x == o) return Value.int(i);
        return Value.int(-1);
    }
    pub fn choose(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        const k = try int(vm, a, 1);
        var it = forms.options(n);
        var i: i32 = 0;
        var o: ?*Node = null;
        while (it.next()) |x| : (i += 1) if (i == k) {
            o = x;
        };
        Page.setChosen(n, o);
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    /// A field as it was at the start.
    pub fn reset(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        n.is.dirty_value = false;
        n.is.dirty_checked = false;
        n.is.mixed = false;
        n.is.checked = n.has("checked");
        n.data = if (n.isEl(.input)) n.attr("value") else null;
        n.sel_start = 0;
        n.sel_end = 0;
        if (n.isEl(.select)) {
            var it = forms.options(n);
            while (it.next()) |o| {
                o.is.dirty_checked = false;
                o.is.selected = o.has("selected");
            }
        }
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    pub fn sel(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        if (!forms.isText(n)) return Value.nil;
        const len = Page.of(vm).lengthOf(n);
        const x = @min(n.sel_start, len);
        const y = @min(n.sel_end, len);
        return Value.count(if (try int(vm, a, 1) == 0) @min(x, y) else @max(x, y));
    }
    pub fn setSel(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        const len: f64 = @floatFromInt(p.lengthOf(n));
        const z = std.math.clamp(try vm.toInteger(arg(a, 2)), 0, len);
        n.sel_start = @intFromFloat(std.math.clamp(try vm.toInteger(arg(a, 1)), 0, z));
        n.sel_end = @intFromFloat(z);
        p.resetBlink();
        return Value.undef;
    }
    pub fn pick(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        p.picking = n;
        var b: [400]u8 = undefined;
        const s = n.attr("accept");
        p.pick_in = null;
        p.out.pick(p.out.ctx, n.has("multiple"), if (s) |x| js.strings.toUtf8(x.chars().sub(0, @min(x.len, 130)), &b) else "");
        return Value.undef;
    }
    pub fn open(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        if (n.isEl(.select)) Page.of(vm).openPopup(n);
        return Value.undef;
    }

    // Pictures and bytes

    pub fn media(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const n = try need(vm, arg(a, 0));
        const m: *page.Media = @ptrCast(@alignCast(n.extra orelse return Value.int(if (try int(vm, a, 1) == 2) 3 else 0)));
        return switch (try int(vm, a, 1)) {
            0 => Value.num(@round(m.nat_w)),
            1 => Value.num(@round(m.nat_h)),
            else => Value.int(switch (m.state) {
                .loading => 1,
                .ready => 2,
                .broken => 3,
            }),
        };
    }
    pub fn png(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return canvas.toPng(vm, try need(vm, arg(a, 0)));
    }
    pub fn base64(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const b = try bytesOf(vm, arg(a, 0));
        const s = try js.strings.alloc8(vm, (b.len + 2) / 3 * 4);
        const o = js.strings.bytes(s);
        const abc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        var i: usize = 0;
        var k: usize = 0;
        while (i < b.len) : (i += 3) {
            const x = (@as(u32, b[i]) << 16) | (if (i + 1 < b.len) @as(u32, b[i + 1]) << 8 else 0) | (if (i + 2 < b.len) b[i + 2] else 0);
            o[k] = abc[x >> 18];
            o[k + 1] = abc[(x >> 12) & 63];
            o[k + 2] = if (i + 1 < b.len) abc[(x >> 6) & 63] else '=';
            o[k + 3] = if (i + 2 < b.len) abc[x & 63] else '=';
            k += 4;
        }
        return Value.str(s);
    }
    pub fn unbase64(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const s = try argText(vm, a, 0);
        return Value.str(try js.strings.latin(vm, Page.unbase64(s, s) orelse return Value.nil));
    }
    pub fn encode(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return typed(vm, try argText(vm, a, 0));
    }
    pub fn decode(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const b = try bytesOf(vm, arg(a, 0));
        return vm.str(if (std.mem.startsWith(u8, b, "\xEF\xBB\xBF")) b[3..] else b);
    }
    pub fn data(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const d = p.inside(try argText(vm, a, 0)) catch return vm.outOfMemory();
        const x = d orelse return Value.nil;
        return Value.obj(try vm.arrayOf(&.{ try vm.str(x.mime), try typed(vm, x.bytes) }));
    }
    pub fn download(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        p.out.download(p.out.ctx, try argText(vm, a, 0), try argText(vm, a, 1), try bytesOf(vm, arg(a, 2)));
        return Value.undef;
    }
    pub fn copy(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        // Somebody waits for the answer.
        const id = if (arg(a, 1).truthy()) p.next_id else 0;
        if (id > 0) p.next_id += 1;
        p.out.copy(p.out.ctx, id, try argText(vm, a, 0));
        return Value.count(id);
    }
    /// What the outside kept of localStorage (0) or sessionStorage (1).
    pub fn given(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return vm.str(Page.of(vm).given[if (arg(a, 0).truthy()) 1 else 0]);
    }
    pub fn cookies(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return vm.str(Page.of(vm).jar);
    }
    pub fn cookie(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        if (p.site.len > 0) p.out.cookie(p.out.ctx, p.site, try argText(vm, a, 0));
        return Value.undef;
    }
    pub fn print(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        p.out.print(p.out.ctx);
        return Value.undef;
    }
    pub fn keep(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const at_ = &p.keep_at[if (arg(a, 0).truthy()) 1 else 0];
        if (p.site.len > 0) at_.* = @min(at_.*, p.out.mono(p.out.ctx) + 250);
        return Value.undef;
    }
    pub fn random(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        return Value.count(@as(u32, @truncate(p.out.random(p.out.ctx) >> 16)));
    }

    // Styles

    pub fn style(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return live(vm, Page.of(vm).style_proto.?, .style, try need(vm, arg(a, 0)), 0, Value.undef);
    }
    pub fn computed(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return live(vm, Page.of(vm).style_proto.?, .computed, try need(vm, arg(a, 0)), 0, Value.str(try str(vm, a, 1)));
    }
    pub fn dataset(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return live(vm, vm.proto.object, .data, try need(vm, arg(a, 0)), 0, Value.undef);
    }
    pub fn styleNames(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.obj(try names_(vm, try styleOf(vm, arg(a, 0))));
    }
    pub fn supports(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.boolean(css.supports(try argText(vm, a, 0)));
    }
    pub fn query(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.boolean(css.mediaList(try argText(vm, a, 0), p.cas.media));
    }
    /// The rules of a sheet, each as its text.
    pub fn rules(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const s = p.cas.sheets.tidyIn(&p.work, try argText(vm, a, 0)) catch |e| return @as(Error, @errorCast(@as(anyerror, e)));
        const o = try vm.newArray(0);
        var i: usize = 0;
        while (i < s.len) {
            const e = css.findAny(s, i, ";{");
            const z = if (e < s.len and s[e] == '{') @min(s.len, css.closing(s, e) + 1) else @min(s.len, e + 1);
            const t = css.trim(s[i..z]);
            if (t.len > 0) try js.object.append(vm, o, try vm.str(t));
            i = z;
        }
        return Value.obj(o);
    }

    // Time and the network

    pub fn timer(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.count(Page.of(vm).timer(arg(a, 0), try vm.toNumber(arg(a, 1)), arg(a, 2).truthy()) catch return vm.outOfMemory());
    }
    pub fn untimer(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const x = try vm.toNumber(arg(a, 0));
        if (x > 0 and x < 4e9) Page.of(vm).untimer(@intFromFloat(x));
        return Value.undef;
    }
    pub fn raf(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        if (!arg(a, 0).isCallable()) return vm.throw(.TypeError, "Failed to execute 'requestAnimationFrame' on 'Window': parameter 1 is not of type 'Function'.", .{});
        const id = p.next_id;
        p.next_id += 1;
        _ = p.rafs.add(&p.mem, .{ .id = id, .f = arg(a, 0) }) catch return vm.outOfMemory();
        return Value.count(id);
    }
    pub fn unraf(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const x = try vm.toNumber(arg(a, 0));
        for ([_]*@TypeOf(p.rafs){ &p.rafs, &p.raf_now }) |l| for (l.slice()) |*r| if (@as(f64, @floatFromInt(r.id)) == x) {
            r.id = 0;
        };
        return Value.undef;
    }
    pub fn frame(vm: *Vm, _: Value, _: []const Value) Error!Value {
        Page.of(vm).looked = true;
        return Value.undef;
    }
    pub fn now(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        const t = p.out.mono(p.out.ctx);
        if (p.born == 0) p.born = t;
        return Value.num(@round(t * 10) / 10);
    }
    pub fn dialog(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const out = p.work.alloc(u8, 4096) catch return vm.outOfMemory();
        const r = p.out.dialog(p.out.ctx, @enumFromInt(std.math.clamp(try int(vm, a, 0), 0, 2)), try argText(vm, a, 1), try argText(vm, a, 2), out);
        // The time the person took is not the script's.
        p.deadline = p.out.mono(p.out.ctx) + p.opt.script_ms;
        return if (r) |s| vm.str(s) else Value.nil;
    }
    pub fn fetch(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const id = p.want(.{ .call = arg(a, 4) }, .{ .id = 0, .what = .fetch, .url = try argText(vm, a, 0), .method = try argText(vm, a, 1), .headers = try argText(vm, a, 2), .body = try bytesOf(vm, arg(a, 3)) }) catch return vm.outOfMemory();
        return Value.count(id);
    }
    /// `fetch` for a stream of events. (url, headers, f)
    pub fn events(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.count(p.want(.{ .call = arg(a, 2) }, .{ .id = 0, .what = .events, .url = try argText(vm, a, 0), .headers = try argText(vm, a, 1) }) catch return vm.outOfMemory());
    }

    // Sockets and workers

    /// (url, "a, b", f): its number; 0: there are none.
    pub fn socket(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.count(p.openSocket(.{ .f = arg(a, 2) }, try argText(vm, a, 0), try argText(vm, a, 1)) catch return vm.outOfMemory());
    }
    pub fn socketSend(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        p.socketCall(.{ .send = .{ .id = try positive(vm, a, 0), .text = arg(a, 1).isString(), .bytes = try bytesOf(vm, arg(a, 1)) } });
        return Value.undef;
    }
    pub fn socketClose(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        p.socketCall(.{ .close = .{ .id = try positive(vm, a, 0), .code = try positive(vm, a, 1), .reason = try argText(vm, a, 2) } });
        return Value.undef;
    }
    /// Whether the keys and the name of the browser are those of a Mac.
    pub fn onMac(_: *Vm, _: Value, _: []const Value) Error!Value {
        return Value.boolean(@import("builtin").os.tag == .macos);
    }
    /// The name of the worker that runs here; null: this is a page.
    pub fn scope(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return if (Page.of(vm).boss) |w| vm.str(w.name) else Value.nil;
    }
    /// (url, is it a module, name): its number; 0: it could not be.
    pub fn hire(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        return Value.count(p.hire(try argText(vm, a, 0), arg(a, 1).truthy(), try argText(vm, a, 2)) catch return vm.outOfMemory());
    }
    pub fn dismiss(vm: *Vm, _: Value, a: []const Value) Error!Value {
        Page.of(vm).dismiss(try positive(vm, a, 0));
        return Value.undef;
    }
    /// (to whom, port, words, arrays of bytes); 0 is the page of a worker.
    pub fn post(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        const l = arg(a, 3).as(.array) orelse return Value.undef;
        const n = js.object.itemsOf(l).len;
        const bins = p.work.alloc([]const u8, n) catch return vm.outOfMemory();
        const said = @import("worker.sig").Said{ .port = try positive(vm, a, 1), .words = try argText(vm, a, 2), .bins = bins, .target = if (arg(a, 4).isNullish()) "" else try argText(vm, a, 4), .origin = p.origin() };
        for (js.object.itemsOf(l), bins) |x, *b| b.* = if (x.as(.typed)) |t| js.object.typedBytes(t) else "";
        const to = try positive(vm, a, 0);
        if (p.boss) |w| w.say(.{ .said = said }) else if (to > 0) p.sayTo(to, said) else if (p.outer) |f| f.out.put(said) catch return vm.outOfMemory();
        return Value.undef;
    }

    // Pages inside of the page

    pub fn origin(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return vm.str(Page.of(vm).origin());
    }
    /// null: this page is not inside of another; else [its name, has it no
    /// origin, is the page around it itself inside of one].
    pub fn around(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        const f = p.outer orelse return Value.nil;
        const mark = p.work.used;
        defer p.work.used = mark;
        const c = if (f.node.attr("name")) |s| s.chars() else vm.empty.chars();
        const name = js.strings.toUtf8(c, p.work.alloc(u8, c.len() * 3) catch return vm.outOfMemory());
        return Value.obj(try vm.arrayOf(&.{ try vm.str(name), Value.boolean(f.sealed), Value.boolean(f.boss.outer != null) }));
    }
    /// The number of the page in an <iframe>; 0: it has none.
    pub fn frameNumber(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const f = Page.of(vm).frameAt(try need(vm, arg(a, 0))) orelse return Value.int(0);
        return Value.count(f.id);
    }
    pub fn frameIs(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean(Page.of(vm).frameOf(try positive(vm, a, 0)) != null);
    }
    /// (its number, url, body or null): goes there.
    pub fn steer(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const f = p.frameOf(try positive(vm, a, 0)) orelse return Value.undef;
        const mark = p.work.used;
        defer p.work.used = mark;
        const sent = arg(a, 2).isString();
        f.order(.{ .url = try argText(vm, a, 1), .body = if (sent) try argText(vm, a, 2) else "", .post = sent }) catch return vm.outOfMemory();
        return Value.undef;
    }
    /// (url, body or null, the one around all): sends the page around this one there.
    pub fn lift(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const f = p.outer orelse return Value.undef;
        const mark = p.work.used;
        defer p.work.used = mark;
        const sent = arg(a, 1).isString();
        f.lift(try argText(vm, a, 0), if (sent) try argText(vm, a, 1) else "", sent, arg(a, 2).truthy());
        return Value.undef;
    }
    /// The sandbox allows no forms.
    pub fn noForms(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const f = Page.of(vm).outer orelse return Value.boolean(false);
        return Value.boolean(!f.may.forms);
    }
    /// self.close()
    pub fn leave(vm: *Vm, _: Value, _: []const Value) Error!Value {
        if (Page.of(vm).boss) |w| w.leaving = true;
        return Value.undef;
    }
    /// importScripts, one of them.
    pub fn bring(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        try p.bring(p.mem.dupe(try argText(vm, a, 0)) catch return vm.outOfMemory());
        return Value.undef;
    }
    pub fn unfetch(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const x = try vm.toNumber(arg(a, 0));
        if (x > 0 and x < 4e9) Page.of(vm).unwant(@intFromFloat(x));
        return Value.undef;
    }

    // The page

    pub fn view(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const o = &Page.of(vm).opt;
        return Value.num(switch (try int(vm, a, 0)) {
            0 => o.w,
            1 => o.h,
            else => o.dpr,
        });
    }
    pub fn ready(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return Value.int(Page.of(vm).ready);
    }
    pub fn quirks(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return Value.boolean(Page.of(vm).doc.quirks);
    }
    pub fn script(vm: *Vm, _: Value, _: []const Value) Error!Value {
        return nodeOr(Page.of(vm).script);
    }
    pub fn write(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        defer p.work.used = mark;
        try p.writeIn(try argText(vm, a, 0));
        return Value.undef;
    }
    pub fn clear(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        if (p.parsed) try p.doc.clear(p.doc.node);
        return Value.undef;
    }
    pub fn at(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const x = try number(vm, a, 0);
        const y = try number(vm, a, 1);
        if (!(x >= 0 and y >= 0 and x < p.opt.w and y < p.opt.h)) return Value.nil;
        return nodeOr(p.at(x, y));
    }
    pub fn modal(vm: *Vm, _: Value, a: []const Value) Error!Value {
        (try need(vm, arg(a, 0))).is.modal = arg(a, 1).truthy();
        Page.of(vm).doc.soil(.style);
        return Value.undef;
    }
    pub fn isModal(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean((try need(vm, arg(a, 0))).is.modal);
    }
    pub fn editable(vm: *Vm, _: Value, a: []const Value) Error!Value {
        return Value.boolean(Page.editRoot(try need(vm, arg(a, 0))) != null);
    }
    pub fn offsetParent(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        try p.flush();
        return nodeOr(offsetParentOf(p, n));
    }
    pub fn innerText(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const n = try need(vm, arg(a, 0));
        try p.flush();
        if (boxes.of(n) == null) return Value.str(try p.doc.textOf(n));
        const mark = p.work.used;
        const was = p.marked;
        const f = p.cas.state.focus;
        defer {
            p.marked = was;
            p.cas.state.focus = f;
            p.work.used = mark;
        }
        p.cas.state.focus = null;
        p.markAll(n);
        return vm.str(css.trim(p.markedText()));
    }
    pub fn command(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const mark = p.work.used;
        const c = (try str(vm, a, 0)).chars();
        if (c.is("copy") or c.is("cut")) {
            const t = p.markedText();
            if (t.len == 0) return Value.no;
            p.out.copy(p.out.ctx, 0, t);
            if (c.is("cut")) p.typeText("");
        } else if (c.is("selectall")) {
            p.markAll(Page.editRoot(p.cas.state.focus) orelse p.doc.node);
        } else if (c.is("inserttext")) {
            p.typeText(try argText(vm, a, 1));
        } else if (c.is("delete")) p.typeText("") else {
            p.once(.warn, "document.execCommand knows only copy, cut, delete, selectAll and insertText in this viewer.");
            return Value.no;
        }
        p.work.used = mark;
        return Value.yes;
    }
    pub fn selected2(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        const i = try int(vm, a, 0);
        const s = p.marked[if (i < 2) 0 else 1];
        if (i & 1 == 0) return nodeOr(s.n);
        return if (s.n == null) Value.nil else Value.count(s.at);
    }
    pub fn setSelected(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        p.marked = .{ .{ .n = Node.from(arg(a, 0)), .at = @intCast(@max(0, try int(vm, a, 1))) }, .{ .n = Node.from(arg(a, 2)), .at = @intCast(@max(0, try int(vm, a, 3))) } };
        for (&p.marked) |*m| m.* = Page.toText(m.*);
        p.resetBlink();
        return Value.undef;
    }
    pub fn selectedText(vm: *Vm, _: Value, _: []const Value) Error!Value {
        const p = Page.of(vm);
        try p.flush();
        const mark = p.work.used;
        defer p.work.used = mark;
        return vm.str(p.markedText());
    }
    pub fn rangeRects(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        try p.flush();
        const mark = p.work.used;
        defer p.work.used = mark;
        const l = p.work.alloc(Rect, 1000) catch return vm.outOfMemory();
        const o = try vm.newArray(4);
        for (rectsBetween(p, .{ .n = Node.from(arg(a, 0)), .at = @intCast(@max(0, try int(vm, a, 1))) }, .{ .n = Node.from(arg(a, 2)), .at = @intCast(@max(0, try int(vm, a, 3))) }, l)) |r| for ([_]f32{ r.x, r.y, r.w, r.h }) |x| try js.object.append(vm, o, Value.num(x));
        return Value.obj(o);
    }
    pub fn watch(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        p.observed = arg(a, 0).truthy();
        p.doc.watched = p.observed or p.custom;
        return Value.undef;
    }
    pub fn custom(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        p.custom = arg(a, 0).truthy();
        p.doc.watched = p.observed or p.custom;
        return Value.undef;
    }
    pub fn dragging(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        p.dragged = Node.from(arg(a, 0));
        p.press = .none;
        return Value.undef;
    }

    // Canvas and drawings

    pub const context = canvas.context;
    pub const pixels = canvas.pixels;
    pub const putPixels = canvas.putPixels;
    pub const measure = canvas.measure;
    pub const matrix = canvas.matrix;
    pub fn bbox(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        try p.flush();
        const r = drawing.boundsOf(p, try need(vm, arg(a, 0))) orelse Rect{};
        return numbers(vm, &.{ r.x, r.y, r.w, r.h });
    }
    pub fn ctm(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        try p.flush();
        const m = drawing.matrixOf(p, try need(vm, arg(a, 0)));
        return numbers(vm, &.{ m.a, m.b, m.c, m.d, m.e, m.f });
    }
    pub fn pathLen(vm: *Vm, _: Value, a: []const Value) Error!Value {
        const p = Page.of(vm);
        return numbers(vm, &drawing.length(p, try need(vm, arg(a, 0)), try number(vm, a, 1)));
    }
};
const bindGeo = geo;
const bindOrder = order;
const rectsBetween = rangeRects;
fn finite(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0;
}
