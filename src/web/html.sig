//! HTML text to a tree, after the parsing rules of the WHATWG standard:
//! implied tags, misnested formatting, tables with stray content, templates,
//! SVG inside. The parser stops at the end of each script so that the page
//! can run it, and goes on when asked.
//!
//! Not here: frameset documents and the rarest table corrections.
const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const entities = @import("html_entities").entities;
const Error = js.Error;
const Node = dom.Node;
const Tag = dom.Tag;
const strings = js.strings;

const Attr = struct { name: *js.String, v: *js.String };
const Token = union(enum) {
    eof,
    text: []const u8,
    comment: []const u8,
    doctype: []const u8,
    start: Start,
    end: struct { name: []const u8, tag: Tag },
};
const Start = struct { name: []const u8, tag: Tag, attrs: []const Attr, closes: bool };
const Mode = enum { before_html, before_head, in_head, after_head, in_body, in_table, in_caption, in_colgroup, in_tbody, in_row, in_cell, in_select, in_template, after_body };

pub const Parser = struct {
    d: *dom.Doc,
    src: []const u8,
    i: usize = 0,
    /// Line of src[lined].
    line: i32 = 1,
    lined: usize = 0,
    /// Where everything goes: the document, or a fragment.
    root: *Node,
    context: ?*Node = null,
    mode: Mode = .before_html,
    stack: [512]*Node = undefined,
    n: usize = 0,
    /// Formatting elements that are open; null is a marker.
    active: [64]?*Node = undefined,
    n_active: usize = 0,
    head: ?*Node = null,
    form: ?*Node = null,
    names: [64]u8 = undefined,
    attrs: [128]Attr = undefined,
    /// After <pre> and <textarea> the first newline is dropped.
    skip_nl: bool = false,
    foster: bool = false,
    /// Tokens written by document.write come first.
    pending: ?*Node = null,

    pub fn init(d: *dom.Doc, src: []const u8) Parser {
        return .{ .d = d, .src = src, .root = d.node };
    }
    /// For innerHTML: the children of `context` go into `into`.
    pub fn fragment(d: *dom.Doc, src: []const u8, context: *Node, into: *Node) Error!void {
        var p = Parser{ .d = d, .src = src, .root = into, .context = context, .mode = .in_body };
        const h = try d.element("html", .html);
        try d.append(into, h);
        p.push(h);
        if (context.kind == .element) p.mode = switch (context.tag) {
            .table => .in_table,
            .tbody, .thead, .tfoot => .in_tbody,
            .tr => .in_row,
            .colgroup => .in_colgroup,
            .caption => .in_caption,
            .select => .in_select,
            .template => .in_template,
            else => .in_body,
        };
        // Scripts that come this way never run.
        while (try p.go()) |s| s.is.started = true;
        try d.remove(h);
        while (h.first) |c| try d.append(into, c);
    }

    /// Goes on to the next script that is to run; null at the end.
    pub fn go(p: *Parser) Error!?*Node {
        while (true) {
            const t = try p.next();
            if (t == .eof) {
                if (p.context == null) try p.finish();
                return null;
            }
            try p.token(t);
            if (p.pending) |s| {
                p.pending = null;
                return s;
            }
        }
    }
    fn finish(p: *Parser) Error!void {
        if (p.n == 0) _ = try p.put("html", .html);
        if (p.head == null) p.head = try p.put("head", .head);
        var x: ?*Node = p.root;
        while (x) |y| : (x = y.after(p.root)) if (y.isEl(.body)) return;
        {
            p.n = 1;
            _ = try p.put("body", .body);
        }
    }

    // ── Tokens ──────────────────────────────────────────────────────────────

    fn next(p: *Parser) Error!Token {
        const s = p.src;
        if (p.i >= s.len) return .eof;
        if (p.n > 0) {
            const c = p.cur();
            if (dom.isRaw(c) or c.isEl(.textarea) or c.isEl(.title)) return p.raw(c);
        }
        if (s[p.i] == '<') {
            const c = if (p.i + 1 < s.len) s[p.i + 1] else 0;
            if (std.ascii.isAlphabetic(c)) return p.startTag();
            if (c == '/') {
                const e = if (p.i + 2 < s.len) s[p.i + 2] else 0;
                if (std.ascii.isAlphabetic(e)) {
                    p.i += 2;
                    const name = p.tagName();
                    p.i = if (std.mem.indexOfScalarPos(u8, s, p.i, '>')) |x| x + 1 else s.len;
                    return .{ .end = .{ .name = name, .tag = dom.tagOf(name) } };
                }
                if (e == '>') {
                    p.i += 3;
                    return p.next();
                }
                return p.bogus(p.i + 2);
            }
            if (c == '?') return p.bogus(p.i + 1);
            if (c == '!') {
                const r = s[p.i + 2 ..];
                if (std.mem.startsWith(u8, r, "--")) {
                    const from = p.i + 4;
                    if (std.mem.startsWith(u8, s[from..], ">")) {
                        p.i = from + 1;
                        return .{ .comment = "" };
                    }
                    const to = std.mem.indexOfPos(u8, s, from, "-->") orelse s.len;
                    p.i = @min(s.len, to + 3);
                    return .{ .comment = s[from..to] };
                }
                if (std.ascii.startsWithIgnoreCase(r, "doctype")) {
                    const from = p.i + 9;
                    const to = std.mem.indexOfScalarPos(u8, s, from, '>') orelse s.len;
                    p.i = @min(s.len, to + 1);
                    return .{ .doctype = s[from..to] };
                }
                if (std.mem.startsWith(u8, r, "[CDATA[") and p.n > 0 and p.cur().ns != .html) {
                    const from = p.i + 9;
                    const to = std.mem.indexOfPos(u8, s, from, "]]>") orelse s.len;
                    p.i = @min(s.len, to + 3);
                    return .{ .text = s[from..to] };
                }
                return p.bogus(p.i + 2);
            }
        }
        const from = p.i;
        p.i = std.mem.indexOfScalarPos(u8, s, p.i + 1, '<') orelse s.len;
        return .{ .text = s[from..p.i] };
    }
    fn bogus(p: *Parser, from: usize) Token {
        const to = std.mem.indexOfScalarPos(u8, p.src, from, '>') orelse p.src.len;
        p.i = @min(p.src.len, to + 1);
        return .{ .comment = p.src[from..to] };
    }
    /// The text up to the end tag of an element whose content is no HTML.
    fn raw(p: *Parser, c: *Node) Token {
        const s = p.src;
        var b: [16]u8 = undefined;
        const name = strings.toUtf8(c.name.?.chars(), &b);
        var i = p.i;
        while (std.mem.indexOfPos(u8, s, i, "</")) |at_| {
            const e = at_ + 2 + name.len;
            if (e <= s.len and std.ascii.eqlIgnoreCase(s[at_ + 2 .. e], name) and (e == s.len or s[e] == '>' or s[e] == '/' or dom.isBlank(s[e]))) {
                if (at_ == p.i) {
                    p.i = if (std.mem.indexOfScalarPos(u8, s, at_, '>')) |x| x + 1 else s.len;
                    return .{ .end = .{ .name = s[at_ + 2 .. e], .tag = c.tag } };
                }
                const from = p.i;
                p.i = at_;
                return .{ .text = s[from..at_] };
            }
            i = at_ + 2;
        }
        const from = p.i;
        p.i = s.len;
        return .{ .text = s[from..] };
    }
    fn tagName(p: *Parser) []const u8 {
        var n: usize = 0;
        while (p.i < p.src.len) : (p.i += 1) {
            const c = p.src[p.i];
            if (dom.isBlank(c) or c == '/' or c == '>') break;
            if (n < p.names.len) {
                p.names[n] = std.ascii.toLower(c);
                n += 1;
            }
        }
        return p.names[0..n];
    }
    fn startTag(p: *Parser) Error!Token {
        const s = p.src;
        const vm = p.d.vm;
        p.i += 1;
        const name = p.tagName();
        const foreign_ = (p.n > 0 and p.cur().ns != .html) or std.mem.eql(u8, name, "svg");
        var n: usize = 0;
        var closes = false;
        while (true) {
            while (p.i < s.len and (dom.isBlank(s[p.i]) or s[p.i] == '/')) {
                closes = s[p.i] == '/';
                p.i += 1;
            }
            if (p.i >= s.len) return .eof;
            if (s[p.i] == '>') {
                p.i += 1;
                break;
            }
            closes = false;
            const from = p.i;
            if (s[p.i] == '=') p.i += 1;
            while (p.i < s.len and !dom.isBlank(s[p.i]) and s[p.i] != '=' and s[p.i] != '>' and s[p.i] != '/') p.i += 1;
            var b: [128]u8 = undefined;
            const at_ = s[from..@min(p.i, from + 128)];
            const an = if (foreign_) at_ else loweredInto(&b, at_);
            while (p.i < s.len and dom.isBlank(s[p.i])) p.i += 1;
            var v = vm.empty;
            if (p.i < s.len and s[p.i] == '=') {
                p.i += 1;
                while (p.i < s.len and dom.isBlank(s[p.i])) p.i += 1;
                if (p.i >= s.len) return .eof;
                const q = s[p.i];
                const a = if (q == '"' or q == '\'') p.i + 1 else p.i;
                const e = if (a != p.i) std.mem.indexOfScalarPos(u8, s, a, q) orelse return blk: {
                    p.i = s.len;
                    break :blk .eof;
                } else std.mem.indexOfAnyPos(u8, s, a, " \t\n\r\x0c>") orelse s.len;
                p.i = if (a != p.i) e + 1 else e;
                v = try p.decoded(s[a..e], true);
            }
            const atom = try strings.atom(vm, an);
            for (p.attrs[0..n]) |x| {
                if (x.name == atom) break;
            } else if (n < p.attrs.len) {
                p.attrs[n] = .{ .name = atom, .v = v };
                n += 1;
            }
        }
        return .{ .start = .{ .name = name, .tag = dom.tagOf(name), .attrs = p.attrs[0..n], .closes = closes } };
    }

    /// Text with its character references put in.
    pub fn decoded(p: *Parser, t: []const u8, in_attr: bool) Error!*js.String {
        const vm = p.d.vm;
        if (std.mem.indexOfAny(u8, t, "&\r\x00") == null) return strings.utf8(vm, t);
        var b = strings.Builder{ .vm = vm };
        var i: usize = 0;
        while (i < t.len) {
            const e = std.mem.indexOfAnyPos(u8, t, i, "&\r\x00") orelse t.len;
            if (e > i) try b.str(try strings.utf8(vm, t[i..e]));
            i = e;
            if (i >= t.len) break;
            if (t[i] == '\r') {
                i += 1;
                if (i >= t.len or t[i] != '\n') try b.unit('\n');
                continue;
            }
            if (t[i] == 0) {
                i += 1;
                continue;
            }
            if (reference(t[i..], in_attr)) |r| {
                try b.point(r.cp);
                i += r.n;
            } else {
                try b.unit('&');
                i += 1;
            }
        }
        return b.done();
    }

    // ── The open elements ───────────────────────────────────────────────────

    fn cur(p: *const Parser) *Node {
        return p.stack[p.n - 1];
    }
    fn push(p: *Parser, n: *Node) void {
        if (p.n < p.stack.len) {
            p.stack[p.n] = n;
            p.n += 1;
        }
    }
    fn isOpen(p: *const Parser, t: Tag) bool {
        for (p.stack[0..p.n]) |x| if (x.isEl(t)) return true;
        return false;
    }
    /// Whether t is open with none of the elements in between that stop
    /// such a search.
    fn inScope(p: *const Parser, t: Tag, extra: enum { none, button, list, table }) bool {
        var i = p.n;
        while (i > 0) {
            i -= 1;
            const x = p.stack[i];
            if (x.isEl(t)) return true;
            if (x.ns != .html) {
                if (x.tag == .foreignObject or x.tag == .desc) return false;
                continue;
            }
            switch (x.tag) {
                .html, .table, .template => return false,
                .applet, .caption, .td, .th, .marquee, .object => if (extra != .table) return false,
                .button => if (extra == .button) return false,
                .ol, .ul => if (extra == .list) return false,
                else => {},
            }
        }
        return false;
    }
    fn popTo(p: *Parser, t: Tag) void {
        while (p.n > 1) {
            p.n -= 1;
            if (p.stack[p.n].isEl(t)) return;
        }
    }
    /// End tags that may be left out.
    fn implied(p: *Parser, except: Tag) void {
        while (p.n > 1) switch (p.cur().tag) {
            .dd, .dt, .li, .optgroup, .option, .p, .rb, .rp, .rt, .rtc => |t| {
                if (t == except) return;
                p.n -= 1;
            },
            else => return,
        };
    }
    fn closeP(p: *Parser) void {
        if (p.inScope(.p, .button)) {
            p.implied(.p);
            p.popTo(.p);
        }
    }

    const Place = struct { parent: *Node, ref: ?*Node };
    fn place(p: *Parser) Place {
        if (p.n == 0) return .{ .parent = p.root, .ref = null };
        const c = p.cur();
        if (p.foster and c.ns == .html) switch (c.tag) {
            .table, .tbody, .tfoot, .thead, .tr => {
                var i = p.n;
                while (i > 0) {
                    i -= 1;
                    const x = p.stack[i];
                    if (x.isEl(.template)) return .{ .parent = x.holder(), .ref = null };
                    if (x.isEl(.table)) {
                        if (x.parent) |q| return .{ .parent = q, .ref = x };
                        return .{ .parent = p.stack[i - 1], .ref = null };
                    }
                }
                return .{ .parent = p.stack[0], .ref = null };
            },
            else => {},
        };
        return .{ .parent = c.holder(), .ref = null };
    }
    fn add(p: *Parser, n: *Node) Error!void {
        const at_ = p.place();
        try p.d.insert(at_.parent, n, at_.ref);
    }
    fn put(p: *Parser, name: []const u8, tag: Tag) Error!*Node {
        _ = tag;
        const n = try p.d.element(name, .html);
        try p.add(n);
        p.push(n);
        return n;
    }
    fn start(p: *Parser, t: Start, ns: dom.Namespace) Error!*Node {
        const n = try p.d.element(if (ns == .svg) svgName(t.name) else t.name, ns);
        for (t.attrs) |a| try p.d.setAttr(n, a.name, a.v);
        // A script tells where its errors are.
        if (n.tag == .script) n.index = p.lineNow();
        try p.add(n);
        p.push(n);
        return n;
    }
    pub fn lineNow(p: *Parser) i32 {
        const to = @min(p.i, p.src.len);
        if (to > p.lined) {
            p.line += @intCast(std.mem.count(u8, p.src[p.lined..to], "\n"));
            p.lined = to;
        }
        return p.line;
    }
    fn text(p: *Parser, s: []const u8) Error!void {
        if (s.len == 0) return;
        const c = p.cur();
        const str = if (dom.isRaw(c)) try p.plain(s) else try p.decoded(s, false);
        if (str.len == 0) return;
        const at_ = p.place();
        const before = if (at_.ref) |r| r.prev else at_.parent.last;
        if (before) |b| if (b.kind == .text) {
            return p.d.setData(b, try strings.concat(p.d.vm, b.data.?, str));
        };
        try p.d.insert(at_.parent, try p.d.text(str), at_.ref);
    }
    fn plain(p: *Parser, s: []const u8) Error!*js.String {
        if (std.mem.indexOfScalar(u8, s, '\r') == null) return strings.utf8(p.d.vm, s);
        var b = strings.Builder{ .vm = p.d.vm };
        var it = std.mem.splitScalar(u8, s, '\r');
        var first = true;
        while (it.next()) |x| {
            if (!first and !std.mem.startsWith(u8, x, "\n")) try b.unit('\n');
            first = false;
            try b.str(try strings.utf8(p.d.vm, x));
        }
        return b.done();
    }
    fn comment(p: *Parser, s: []const u8) Error!void {
        const n = try p.d.new(.comment, null);
        n.data = try strings.utf8(p.d.vm, s);
        if (p.n == 0) return p.d.append(p.root, n);
        try p.add(n);
    }

    // ── Formatting ──────────────────────────────────────────────────────────

    fn remember(p: *Parser, n: *Node) void {
        // No more than three alike.
        var same: usize = 0;
        var i = p.n_active;
        while (i > 0) {
            i -= 1;
            const x = p.active[i] orelse break;
            if (x.tag == n.tag and x.n_attrs == n.n_attrs and alike(x, n)) {
                same += 1;
                if (same == 3) {
                    p.forget(i);
                    break;
                }
            }
        }
        if (p.n_active == p.active.len) p.forget(0);
        p.active[p.n_active] = n;
        p.n_active += 1;
    }
    fn alike(x: *Node, y: *Node) bool {
        const l = x.attrs orelse return true;
        for (l[0..x.n_attrs]) |a| {
            const b = y.attrAtom(a.name) orelse return false;
            if (!a.v.chars().eql(b.chars())) return false;
        }
        return true;
    }
    fn forget(p: *Parser, i: usize) void {
        std.mem.copyForwards(?*Node, p.active[i .. p.n_active - 1], p.active[i + 1 .. p.n_active]);
        p.n_active -= 1;
    }
    fn marker(p: *Parser) void {
        if (p.n_active == p.active.len) p.forget(0);
        p.active[p.n_active] = null;
        p.n_active += 1;
    }
    fn toMarker(p: *Parser) void {
        while (p.n_active > 0) {
            p.n_active -= 1;
            if (p.active[p.n_active] == null) return;
        }
    }
    fn at(p: *const Parser, n: *const Node) ?usize {
        for (p.stack[0..p.n], 0..) |x, i| if (x == n) return i;
        return null;
    }
    fn reopen(p: *Parser) Error!void {
        var i = p.n_active;
        while (i > 0) {
            const x = p.active[i - 1] orelse break;
            if (p.at(x) != null) break;
            i -= 1;
        }
        while (i < p.n_active) : (i += 1) {
            const n = try p.copy(p.active[i].?);
            try p.add(n);
            p.push(n);
            p.active[i] = n;
        }
    }
    fn copy(p: *Parser, n: *Node) Error!*Node {
        const c = try p.d.clone(n, false);
        return c;
    }
    /// The end tag of a formatting element, whatever was opened meanwhile.
    fn adopt(p: *Parser, tag: Tag) Error!void {
        if (p.cur().isEl(tag)) {
            const c = p.cur();
            const known = for (p.active[0..p.n_active]) |x| {
                if (x == c) break true;
            } else false;
            if (!known) {
                p.n -= 1;
                return;
            }
        }
        for (0..8) |_| {
            var fi = p.n_active;
            const f = while (fi > 0) {
                fi -= 1;
                const x = p.active[fi] orelse return p.anyEnd(tag);
                if (x.tag == tag) break x;
            } else return p.anyEnd(tag);
            const fs = p.at(f) orelse return p.forget(fi);
            if (!p.inScope(tag, .none)) return;
            // The furthest special element inside it
            var bi = fs + 1;
            while (bi < p.n and !special(p.stack[bi])) bi += 1;
            if (bi == p.n) {
                p.n = fs;
                p.forget(fi);
                return;
            }
            const block = p.stack[bi];
            const above = p.stack[fs - 1];
            var mark = fi;
            var last = block;
            var i = bi;
            var inner: usize = 0;
            while (true) {
                inner += 1;
                i -= 1;
                var n = p.stack[i];
                if (n == f) break;
                const ai = for (p.active[0..p.n_active], 0..) |x, k| {
                    if (x == n) break k;
                } else null;
                if (ai == null or inner > 3) {
                    if (ai) |k| {
                        p.forget(k);
                        if (k < mark) mark -= 1;
                    }
                    std.mem.copyForwards(*Node, p.stack[i .. p.n - 1], p.stack[i + 1 .. p.n]);
                    p.n -= 1;
                    continue;
                }
                n = try p.copy(n);
                p.stack[i] = n;
                p.active[ai.?] = n;
                if (last == block) mark = ai.? + 1;
                try p.d.append(n, last);
                last = n;
            }
            const keep = p.n;
            p.n = fs;
            const was = p.foster;
            p.foster = switch (above.tag) {
                .table, .tbody, .tfoot, .thead, .tr => true,
                else => false,
            };
            try p.add(last);
            p.foster = was;
            p.n = keep;
            const c = try p.copy(f);
            while (block.first) |x| try p.d.append(c, x);
            try p.d.append(block, c);
            const old = for (p.active[0..p.n_active], 0..) |x, k| {
                if (x == f) break k;
            } else unreachable;
            p.forget(old);
            if (old < mark) mark -= 1;
            std.mem.copyBackwards(?*Node, p.active[mark + 1 .. p.n_active + 1], p.active[mark..p.n_active]);
            p.active[mark] = c;
            p.n_active += 1;
            const si = p.at(f).?;
            std.mem.copyForwards(*Node, p.stack[si .. p.n - 1], p.stack[si + 1 .. p.n]);
            const nb = p.at(block).?;
            std.mem.copyBackwards(*Node, p.stack[nb + 2 .. p.n], p.stack[nb + 1 .. p.n - 1]);
            p.stack[nb + 1] = c;
        }
    }
    fn anyEnd(p: *Parser, tag: Tag) void {
        p.anyEndNamed(tag, null);
    }
    fn anyEndNamed(p: *Parser, tag: Tag, name: ?[]const u8) void {
        var i = p.n;
        while (i > 1) {
            i -= 1;
            const x = p.stack[i];
            if (x.tag == tag and (name == null or x.name.?.chars().is(name.?))) {
                p.implied(tag);
                p.n = i;
                return;
            }
            if (special(x)) return;
        }
    }

    // ── What each token does ────────────────────────────────────────────────

    fn token(p: *Parser, t0: Token) Error!void {
        var t = t0;
        if (p.skip_nl) {
            p.skip_nl = false;
            if (t == .text and t.text.len > 0) {
                if (std.mem.startsWith(u8, t.text, "\r\n")) t.text = t.text[2..] else if (t.text[0] == '\n') t.text = t.text[1..];
            }
        }
        if (p.n > 0) {
            const c = p.cur();
            if (dom.isRaw(c) or c.isEl(.textarea) or c.isEl(.title)) switch (t) {
                .text => |s| return p.text(s),
                .end => {
                    p.n -= 1;
                    if (c.isEl(.script)) p.pending = c;
                    return;
                },
                else => return,
            };
            if (c.ns != .html and try p.foreign(t)) return;
        }
        return p.dispatch(t);
    }
    fn dispatch(p: *Parser, t: Token) Error!void {
        if (t == .comment) return p.comment(t.comment);
        if (t == .doctype) {
            if (p.mode == .before_html and p.n == 0) {
                const n = try p.d.new(.doctype, null);
                n.name = try strings.atom(p.d.vm, "html");
                try p.d.append(p.root, n);
                if (p.root.first == n or p.root.first.?.kind == .comment) p.d.quirks = false;
            }
            return;
        }
        switch (p.mode) {
            .before_html => {
                if (t == .text and blank(t.text)) return;
                p.mode = .before_head;
                if (t == .start and t.start.tag == .html) {
                    _ = try p.start(t.start, .html);
                    return;
                }
                _ = try p.put("html", .html);
                return p.dispatch(t);
            },
            .before_head => {
                if (t == .text and blank(t.text)) return;
                if (t == .start and t.start.tag == .html) return p.merge(t.start, 0);
                p.mode = .in_head;
                if (t == .start and t.start.tag == .head) {
                    p.head = try p.start(t.start, .html);
                    return;
                }
                p.head = try p.put("head", .head);
                return p.dispatch(t);
            },
            .in_head => {
                switch (t) {
                    .text => |s| if (blank(s)) return p.text(s),
                    .start => |x| if (try p.headTag(x)) return,
                    .end => |x| switch (x.tag) {
                        .head => {
                            p.n -= 1;
                            p.mode = .after_head;
                            return;
                        },
                        .body, .html, .br => {},
                        .template => return p.endTemplate(),
                        else => return,
                    },
                    else => {},
                }
                p.n = 1;
                p.mode = .after_head;
                return p.dispatch(t);
            },
            .after_head => {
                switch (t) {
                    .text => |s| if (blank(s)) return p.text(s),
                    .start => |x| switch (x.tag) {
                        .html => return p.merge(x, 0),
                        .body => {
                            _ = try p.start(x, .html);
                            p.mode = .in_body;
                            return;
                        },
                        .head => return,
                        .base, .link, .meta, .noframes, .script, .style, .template, .title => {
                            // They still belong to the head.
                            p.push(p.head.?);
                            _ = try p.headTag(x);
                            if (p.at(p.head.?)) |i| {
                                std.mem.copyForwards(*Node, p.stack[i .. p.n - 1], p.stack[i + 1 .. p.n]);
                                p.n -= 1;
                            }
                            return;
                        },
                        else => {},
                    },
                    .end => |x| switch (x.tag) {
                        .body, .html, .br => {},
                        else => return,
                    },
                    else => {},
                }
                _ = try p.put("body", .body);
                p.mode = .in_body;
                return p.dispatch(t);
            },
            .after_body => {
                if (t == .text and blank(t.text)) return p.body(t);
                if (t == .end and t.end.tag == .html) return;
                p.mode = .in_body;
                return p.dispatch(t);
            },
            .in_body => return p.body(t),
            .in_template => return p.template(t),
            .in_select => return p.select(t),
            else => return p.table(t),
        }
    }
    fn merge(p: *Parser, t: Start, i: usize) Error!void {
        if (i >= p.n) return;
        const n = p.stack[i];
        for (t.attrs) |a| if (n.attrAtom(a.name) == null) try p.d.setAttr(n, a.name, a.v);
    }
    fn headTag(p: *Parser, t: Start) Error!bool {
        switch (t.tag) {
            .html => try p.merge(t, 0),
            .base, .basefont, .bgsound, .link, .meta => {
                _ = try p.start(t, .html);
                p.n -= 1;
            },
            // (scripts are on: noscript stays shut)
            .title, .style, .script, .noframes => _ = try p.start(t, .html),
            .noscript => {
                const n = try p.start(t, .html);
                p.n -= 1;
                const from = p.i;
                const end = std.ascii.findIgnoreCasePos(p.src, from, "</noscript") orelse p.src.len;
                const s = try strings.utf8(p.d.vm, p.src[from..end]);
                if (s.len > 0) try p.d.append(n, try p.d.text(s));
                p.i = if (std.mem.indexOfScalarPos(u8, p.src, end, '>')) |x| x + 1 else p.src.len;
            },
            .template => {
                const up = p.place().parent;
                const n = try p.start(t, .html);
                // A shadow tree that is written in the page
                if (p.context == null and n.has("shadowrootmode") and up.kind == .element and up.shade == null) {
                    n.content = try p.d.attachShade(up);
                    try p.d.remove(n);
                }
                p.marker();
                p.mode = .in_template;
            },
            .head => {},
            else => return false,
        }
        return true;
    }
    fn endTemplate(p: *Parser) void {
        if (!p.isOpen(.template)) return;
        p.popTo(.template);
        p.toMarker();
        p.reset();
    }
    /// The mode that the open elements ask for.
    fn reset(p: *Parser) void {
        var i = p.n;
        while (i > 0) {
            i -= 1;
            const x = p.stack[i];
            if (x.ns != .html) continue;
            p.mode = switch (x.tag) {
                .select => .in_select,
                .td, .th => .in_cell,
                .tr => .in_row,
                .tbody, .thead, .tfoot => .in_tbody,
                .caption => .in_caption,
                .colgroup => .in_colgroup,
                .table => .in_table,
                .template => .in_template,
                .head => .in_head,
                .body => .in_body,
                .html => if (p.context != null) .in_body else if (p.head == null) .before_head else .after_head,
                else => continue,
            };
            return;
        }
        p.mode = .in_body;
    }
    fn template(p: *Parser, t: Token) Error!void {
        switch (t) {
            .start => |x| switch (x.tag) {
                .base, .link, .meta, .script, .style, .template, .title => {
                    _ = try p.headTag(x);
                    return;
                },
                .caption, .colgroup, .tbody, .tfoot, .thead => p.mode = .in_table,
                .col => p.mode = .in_colgroup,
                .tr => p.mode = .in_tbody,
                .td, .th => p.mode = .in_row,
                else => p.mode = .in_body,
            },
            .end => |x| {
                if (x.tag == .template) p.endTemplate();
                return;
            },
            else => return p.body(t),
        }
        // Rows and cells without their table are taken as they are.
        if (p.mode != .in_body and t == .start) {
            _ = try p.start(t.start, .html);
            p.mode = switch (t.start.tag) {
                .tr => .in_row,
                .td, .th => .in_cell,
                .tbody, .thead, .tfoot => .in_tbody,
                .colgroup => .in_colgroup,
                else => .in_table,
            };
            if (p.mode == .in_cell) p.marker();
            return;
        }
        return p.dispatch(t);
    }

    fn body(p: *Parser, t: Token) Error!void {
        switch (t) {
            .text => |s| {
                try p.reopen();
                try p.text(s);
            },
            .start => |x| try p.bodyStart(x),
            .end => |x| try p.bodyEnd(x.name, x.tag),
            else => {},
        }
    }
    fn bodyStart(p: *Parser, t: Start) Error!void {
        switch (t.tag) {
            .html => try p.merge(t, 0),
            .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title, .noscript => _ = try p.headTag(t),
            .body => if (p.n > 1 and p.stack[1].isEl(.body)) try p.merge(t, 1),
            .address, .article, .aside, .blockquote, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .main, .menu, .nav, .ol, .p, .search, .section, .summary, .ul => {
                p.closeP();
                _ = try p.start(t, .html);
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                p.closeP();
                if (isHeading(p.cur())) p.n -= 1;
                _ = try p.start(t, .html);
            },
            .pre, .listing => {
                p.closeP();
                _ = try p.start(t, .html);
                p.skip_nl = true;
            },
            .form => {
                if (p.form != null and !p.isOpen(.template)) return;
                p.closeP();
                const n = try p.start(t, .html);
                if (!p.isOpen(.template)) p.form = n;
            },
            .li => {
                var i = p.n;
                while (i > 0) {
                    i -= 1;
                    const x = p.stack[i];
                    if (x.isEl(.li)) {
                        p.implied(.li);
                        p.popTo(.li);
                        break;
                    }
                    if (special(x) and !(x.isEl(.address) or x.isEl(.div) or x.isEl(.p))) break;
                }
                p.closeP();
                _ = try p.start(t, .html);
            },
            .dd, .dt => {
                var i = p.n;
                while (i > 0) {
                    i -= 1;
                    const x = p.stack[i];
                    if (x.isEl(.dd) or x.isEl(.dt)) {
                        p.implied(x.tag);
                        p.popTo(x.tag);
                        break;
                    }
                    if (special(x) and !(x.isEl(.address) or x.isEl(.div) or x.isEl(.p))) break;
                }
                p.closeP();
                _ = try p.start(t, .html);
            },
            .plaintext => {
                p.closeP();
                _ = try p.start(t, .html);
            },
            .button => {
                if (p.inScope(.button, .none)) {
                    p.implied(.other);
                    p.popTo(.button);
                }
                try p.reopen();
                _ = try p.start(t, .html);
            },
            .a => {
                var i = p.n_active;
                while (i > 0) {
                    i -= 1;
                    const x = p.active[i] orelse break;
                    if (x.tag == .a) {
                        try p.adopt(.a);
                        for (p.active[0..p.n_active], 0..) |y, k| if (y == x) {
                            p.forget(k);
                            break;
                        };
                        if (p.at(x)) |k| {
                            std.mem.copyForwards(*Node, p.stack[k .. p.n - 1], p.stack[k + 1 .. p.n]);
                            p.n -= 1;
                        }
                        break;
                    }
                }
                try p.reopen();
                p.remember(try p.start(t, .html));
            },
            .b, .big, .code, .em, .font, .i, .s, .small, .strike, .strong, .tt, .u => {
                try p.reopen();
                p.remember(try p.start(t, .html));
            },
            .nobr => {
                try p.reopen();
                if (p.inScope(.nobr, .none)) {
                    try p.adopt(.nobr);
                    try p.reopen();
                }
                p.remember(try p.start(t, .html));
            },
            .applet, .marquee, .object => {
                try p.reopen();
                _ = try p.start(t, .html);
                p.marker();
            },
            .table => {
                if (!p.d.quirks) p.closeP();
                _ = try p.start(t, .html);
                p.mode = .in_table;
            },
            .area, .br, .embed, .img, .image, .wbr, .input => {
                try p.reopen();
                var x = t;
                if (t.tag == .image) {
                    x.name = "img";
                    x.tag = .img;
                }
                _ = try p.start(x, .html);
                p.n -= 1;
            },
            .param, .source, .track => {
                _ = try p.start(t, .html);
                p.n -= 1;
            },
            .hr => {
                p.closeP();
                _ = try p.start(t, .html);
                p.n -= 1;
            },
            .textarea => {
                _ = try p.start(t, .html);
                p.skip_nl = true;
            },
            .xmp => {
                p.closeP();
                try p.reopen();
                _ = try p.start(t, .html);
            },
            .iframe, .noembed => _ = try p.start(t, .html),
            .select => {
                try p.reopen();
                _ = try p.start(t, .html);
                p.mode = .in_select;
            },
            .optgroup, .option => {
                if (p.cur().isEl(.option)) p.n -= 1;
                try p.reopen();
                _ = try p.start(t, .html);
            },
            .rb, .rtc, .rp, .rt => {
                if (p.inScope(.ruby, .none)) p.implied(if (t.tag == .rp or t.tag == .rt) .rtc else .other);
                _ = try p.start(t, .html);
            },
            .svg, .math => {
                try p.reopen();
                _ = try p.start(t, if (t.tag == .svg) .svg else .math);
                if (t.closes) p.n -= 1;
            },
            .caption, .col, .colgroup, .frame, .head, .tbody, .td, .tfoot, .th, .thead, .tr => {},
            else => {
                try p.reopen();
                _ = try p.start(t, .html);
            },
        }
    }
    fn bodyEnd(p: *Parser, name: []const u8, tag: Tag) Error!void {
        switch (tag) {
            .template => p.endTemplate(),
            .body => if (p.inScope(.body, .none)) {
                p.mode = .after_body;
            },
            .html => if (p.inScope(.body, .none)) {
                p.mode = .after_body;
            },
            .address, .article, .aside, .blockquote, .button, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .listing, .main, .menu, .nav, .ol, .pre, .search, .section, .summary, .ul => if (p.inScope(tag, .none)) {
                p.implied(.other);
                p.popTo(tag);
            },
            .form => {
                const f = p.form;
                p.form = null;
                if (f) |n| if (p.at(n)) |i| {
                    p.implied(.other);
                    const k = if (i < p.n) i else return;
                    std.mem.copyForwards(*Node, p.stack[k .. p.n - 1], p.stack[k + 1 .. p.n]);
                    p.n -= 1;
                };
            },
            .p => {
                if (!p.inScope(.p, .button)) _ = try p.put("p", .p);
                p.closeP();
            },
            .li => if (p.inScope(.li, .list)) {
                p.implied(.li);
                p.popTo(.li);
            },
            .dd, .dt => if (p.inScope(tag, .none)) {
                p.implied(tag);
                p.popTo(tag);
            },
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                const any = for ([_]Tag{ .h1, .h2, .h3, .h4, .h5, .h6 }) |h| {
                    if (p.inScope(h, .none)) break true;
                } else false;
                if (!any) return;
                p.implied(.other);
                while (p.n > 1) {
                    p.n -= 1;
                    if (isHeading(p.stack[p.n])) break;
                }
            },
            .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => try p.adopt(tag),
            .applet, .marquee, .object => if (p.inScope(tag, .none)) {
                p.implied(.other);
                p.popTo(tag);
                p.toMarker();
            },
            .br => {
                try p.reopen();
                _ = try p.put("br", .br);
                p.n -= 1;
            },
            else => p.anyEndNamed(tag, name),
        }
    }

    fn select(p: *Parser, t: Token) Error!void {
        switch (t) {
            .text => |s| try p.text(s),
            .start => |x| switch (x.tag) {
                .option, .optgroup, .hr => {
                    if (p.cur().isEl(.option)) p.n -= 1;
                    if (x.tag != .option and p.cur().isEl(.optgroup)) p.n -= 1;
                    _ = try p.start(x, .html);
                    if (x.tag == .hr) p.n -= 1;
                },
                .select => {
                    p.popTo(.select);
                    p.reset();
                },
                .input, .textarea, .button => {
                    p.popTo(.select);
                    p.reset();
                    return p.dispatch(t);
                },
                .script, .template => _ = try p.headTag(x),
                .td, .th, .tr, .tbody, .table => {
                    p.popTo(.select);
                    p.reset();
                    return p.dispatch(t);
                },
                else => {},
            },
            .end => |x| switch (x.tag) {
                .optgroup => {
                    if (p.cur().isEl(.option)) p.n -= 1;
                    if (p.cur().isEl(.optgroup)) p.n -= 1;
                },
                .option => if (p.cur().isEl(.option)) {
                    p.n -= 1;
                },
                .select => {
                    p.popTo(.select);
                    p.reset();
                },
                .template => p.endTemplate(),
                .td, .th, .tr, .tbody, .thead, .tfoot, .table => {
                    p.popTo(.select);
                    p.reset();
                    return p.dispatch(t);
                },
                else => {},
            },
            else => {},
        }
    }

    fn popUntil(p: *Parser, comptime list: []const Tag) void {
        while (p.n > 1) {
            const c = p.cur();
            if (c.isEl(.html) or c.isEl(.template)) return;
            inline for (list) |t| if (c.isEl(t)) return;
            p.n -= 1;
        }
    }
    fn table(p: *Parser, t: Token) Error!void {
        const tag: Tag = switch (t) {
            .start => |x| x.tag,
            .end => |x| x.tag,
            else => .other,
        };
        const starts = t == .start;
        switch (p.mode) {
            .in_caption => {
                const ends = if (starts) switch (tag) {
                    .caption, .col, .colgroup, .tbody, .td, .tfoot, .th, .thead, .tr => true,
                    else => false,
                } else tag == .caption or tag == .table;
                if (t == .text or !ends) return p.body(t);
                p.popTo(.caption);
                p.toMarker();
                p.mode = .in_table;
                if (!starts and tag == .caption) return;
                return p.dispatch(t);
            },
            .in_colgroup => {
                if (t == .text and blank(t.text)) return p.text(t.text);
                if (starts and tag == .col) {
                    _ = try p.start(t.start, .html);
                    p.n -= 1;
                    return;
                }
                if (!p.cur().isEl(.colgroup)) {
                    p.mode = .in_table;
                    return if (p.context != null) {} else p.dispatch(t);
                }
                p.n -= 1;
                p.mode = .in_table;
                if (t == .end and tag == .colgroup) return;
                return p.dispatch(t);
            },
            .in_cell => {
                switch (tag) {
                    .td, .th => if (!starts) {
                        if (!p.inScope(tag, .table)) return;
                        p.popTo(tag);
                        p.toMarker();
                        p.mode = .in_row;
                        return;
                    } else {},
                    .caption, .col, .colgroup, .tbody, .tfoot, .thead, .tr => {},
                    .table => if (starts) return p.body(t),
                    else => return p.body(t),
                }
                if (!starts and tag != .td and tag != .th and !p.inScope(tag, .table)) return;
                // Closes the cell.
                p.popUntil(&.{ .td, .th });
                if (p.n > 1) p.n -= 1;
                p.toMarker();
                p.mode = .in_row;
                return p.dispatch(t);
            },
            .in_row => switch (tag) {
                .td, .th => if (starts) {
                    p.popUntil(&.{.tr});
                    _ = try p.start(t.start, .html);
                    p.mode = .in_cell;
                    p.marker();
                    return;
                },
                .tr => {
                    p.popUntil(&.{.tr});
                    if (p.cur().isEl(.tr)) p.n -= 1;
                    p.mode = .in_tbody;
                    if (!starts) return;
                    return p.dispatch(t);
                },
                .caption, .col, .colgroup, .tbody, .tfoot, .thead, .table => if (starts or tag != .caption) {
                    if (starts and tag == .table) return p.inTable(t, tag, starts);
                    if (!p.inScope(.tr, .table)) return;
                    p.popUntil(&.{.tr});
                    p.n -= 1;
                    p.mode = .in_tbody;
                    return p.dispatch(t);
                },
                else => {},
            },
            .in_tbody => switch (tag) {
                .tr => if (starts) {
                    p.popUntil(&.{ .tbody, .thead, .tfoot });
                    _ = try p.start(t.start, .html);
                    p.mode = .in_row;
                    return;
                },
                .td, .th => if (starts) {
                    p.popUntil(&.{ .tbody, .thead, .tfoot });
                    _ = try p.put("tr", .tr);
                    p.mode = .in_row;
                    return p.dispatch(t);
                },
                .tbody, .tfoot, .thead, .caption, .col, .colgroup, .table => if (!(starts and tag == .table)) {
                    if (!starts and tag != .table and !p.inScope(tag, .table)) return;
                    p.popUntil(&.{ .tbody, .thead, .tfoot });
                    if (p.n > 1 and !p.cur().isEl(.template)) p.n -= 1;
                    p.mode = .in_table;
                    if (!starts and tag != .table) return;
                    return p.dispatch(t);
                },
                else => {},
            },
            else => {},
        }
        return p.inTable(t, tag, starts);
    }
    fn inTable(p: *Parser, t: Token, tag: Tag, starts: bool) Error!void {
        if (t == .text and blank(t.text)) switch (p.cur().tag) {
            .table, .tbody, .thead, .tfoot, .tr => return p.text(t.text),
            else => {},
        };
        if (t == .start) switch (tag) {
            .caption => {
                p.popUntil(&.{.table});
                p.marker();
                _ = try p.start(t.start, .html);
                p.mode = .in_caption;
                return;
            },
            .colgroup => {
                p.popUntil(&.{.table});
                _ = try p.start(t.start, .html);
                p.mode = .in_colgroup;
                return;
            },
            .col => {
                p.popUntil(&.{.table});
                _ = try p.put("colgroup", .colgroup);
                p.mode = .in_colgroup;
                return p.dispatch(t);
            },
            .tbody, .tfoot, .thead => {
                p.popUntil(&.{.table});
                _ = try p.start(t.start, .html);
                p.mode = .in_tbody;
                return;
            },
            .td, .th, .tr => {
                p.popUntil(&.{.table});
                _ = try p.put("tbody", .tbody);
                p.mode = .in_tbody;
                return p.dispatch(t);
            },
            .table => {
                if (!p.inScope(.table, .table)) return;
                p.popTo(.table);
                p.reset();
                return p.dispatch(t);
            },
            .style, .script, .template => {
                _ = try p.headTag(t.start);
                return;
            },
            .input => for (t.start.attrs) |a| {
                if (a.name.chars().is("type") and dom.same(a.v.chars(), "hidden")) {
                    _ = try p.start(t.start, .html);
                    p.n -= 1;
                    return;
                }
            },
            .form => {
                if (p.form != null) return;
                p.form = try p.start(t.start, .html);
                p.n -= 1;
                return;
            },
            else => {},
        } else if (t == .end) switch (tag) {
            .table => {
                if (!p.inScope(.table, .table)) return;
                p.popTo(.table);
                p.reset();
                return;
            },
            .body, .caption, .col, .colgroup, .html, .tbody, .td, .tfoot, .th, .thead, .tr => return,
            .template => return p.endTemplate(),
            else => {},
        };
        _ = starts;
        // What has no place in a table goes in front of it.
        p.foster = true;
        defer p.foster = false;
        return p.body(t);
    }

    /// Inside svg and math. False: it is HTML's.
    fn foreign(p: *Parser, t: Token) Error!bool {
        const c = p.cur();
        const html_point = c.ns == .svg and (c.tag == .foreignObject or c.tag == .desc or c.tag == .title);
        switch (t) {
            .text => |s| {
                try p.text(s);
                return true;
            },
            .start => |x| {
                if (html_point) return false;
                switch (x.tag) {
                    .b, .big, .blockquote, .body, .br, .center, .code, .dd, .div, .dl, .dt, .em, .embed, .h1, .h2, .h3, .h4, .h5, .h6, .head, .hr, .i, .img, .li, .listing, .menu, .meta, .nobr, .ol, .p, .pre, .ruby, .s, .small, .span, .strong, .strike, .sub, .sup, .table, .tt, .u, .ul, .@"var" => {
                        while (p.n > 1 and p.cur().ns != .html) p.n -= 1;
                        return false;
                    },
                    else => {},
                }
                const n = try p.start(x, c.ns);
                if (x.closes) {
                    p.n -= 1;
                    if (n.tag == .script) p.pending = n;
                }
                return true;
            },
            .end => |x| {
                var i = p.n;
                while (i > 1) {
                    i -= 1;
                    const n = p.stack[i];
                    if (n.ns == .html) return false;
                    if (dom.same(n.name.?.chars(), x.name)) {
                        if (n.tag == .script) p.pending = n;
                        p.n = i;
                        return true;
                    }
                }
                return true;
            },
            .comment => |s| {
                try p.comment(s);
                return true;
            },
            else => return true,
        }
    }
};

fn blank(s: []const u8) bool {
    for (s) |c| if (!dom.isBlank(c)) return false;
    return true;
}
fn isHeading(n: *const Node) bool {
    return n.ns == .html and switch (n.tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    };
}
fn special(n: *const Node) bool {
    if (n.ns != .html) return n.tag == .foreignObject or n.tag == .desc;
    return switch (n.tag) {
        .address, .applet, .area, .article, .aside, .base, .basefont, .bgsound, .blockquote, .body, .br, .button, .caption, .center, .col, .colgroup, .dd, .details, .dir, .div, .dl, .dt, .embed, .fieldset, .figcaption, .figure, .footer, .form, .frame, .frameset, .h1, .h2, .h3, .h4, .h5, .h6, .head, .header, .hgroup, .hr, .html, .iframe, .img, .input, .li, .link, .listing, .main, .marquee, .menu, .meta, .nav, .noembed, .noframes, .noscript, .object, .ol, .p, .param, .plaintext, .pre, .script, .search, .section, .select, .source, .style, .summary, .table, .tbody, .td, .template, .textarea, .tfoot, .th, .thead, .title, .tr, .track, .ul, .wbr, .xmp => true,
        else => false,
    };
}
/// The parser hears names in small letters; these have capitals.
fn svgName(n: []const u8) []const u8 {
    const list = [_][]const u8{ "linearGradient", "radialGradient", "clipPath", "foreignObject", "textPath", "animateTransform", "animateMotion", "feBlend", "feColorMatrix", "feComposite", "feDropShadow", "feFlood", "feGaussianBlur", "feMerge", "feMergeNode", "feOffset", "feTurbulence", "feDisplacementMap" };
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, n)) return x;
    return n;
}

pub const Reference = struct { cp: u32, n: usize };
/// The character reference that t starts with.
pub fn reference(t: []const u8, in_attr: bool) ?Reference {
    if (t.len < 3) return null;
    if (t[1] == '#') {
        const hex = t[2] == 'x' or t[2] == 'X';
        var i: usize = if (hex) 3 else 2;
        const from = i;
        var x: u32 = 0;
        while (i < t.len) : (i += 1) {
            const d = std.fmt.charToDigit(t[i], if (hex) 16 else 10) catch break;
            x = @min(0x110000, x * (if (hex) @as(u32, 16) else 10) + d);
        }
        if (i == from) return null;
        if (i < t.len and t[i] == ';') i += 1;
        const c1 = [_]u16{ 0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160, 0x2039, 0x152, 0x8D, 0x17D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178 };
        if (x >= 0x80 and x < 0xA0) x = c1[x - 0x80];
        if (x == 0 or x > 0x10FFFF or (x >= 0xD800 and x < 0xE000)) x = 0xFFFD;
        return .{ .cp = x, .n = i };
    }
    var e: usize = 1;
    while (e < t.len and e < 32 and std.ascii.isAlphanumeric(t[e])) e += 1;
    const name = t[1..e];
    if (e < t.len and t[e] == ';') {
        if (named(name)) |cp| return .{ .cp = cp, .n = e + 1 };
        return null;
    }
    // The old ones work without the semicolon.
    if (in_attr) return null;
    for ([_][]const u8{ "amp", "lt", "gt", "quot", "nbsp", "copy", "reg" }) |x| if (std.mem.startsWith(u8, name, x)) return .{ .cp = named(x).?, .n = 1 + x.len };
    return null;
}
const more = [_]struct { []const u8, u32 }{
    .{ "apos", '\'' },      .{ "check", 0x2713 },    .{ "checkmark", 0x2713 }, .{ "cross", 0x2717 },   .{ "star", 0x2606 },    .{ "starf", 0x2605 },  .{ "bigstar", 0x2605 },
    .{ "phone", 0x260E },   .{ "hearts", 0x2665 },   .{ "lbrace", '{' },       .{ "rbrace", '}' },     .{ "lcub", '{' },       .{ "rcub", '}' },      .{ "lbrack", '[' },
    .{ "rbrack", ']' },     .{ "lsqb", '[' },        .{ "rsqb", ']' },         .{ "lpar", '(' },       .{ "rpar", ')' },       .{ "num", '#' },       .{ "dollar", '$' },
    .{ "percnt", '%' },     .{ "ast", '*' },         .{ "plus", '+' },         .{ "comma", ',' },      .{ "period", '.' },     .{ "sol", '/' },       .{ "colon", ':' },
    .{ "semi", ';' },       .{ "equals", '=' },      .{ "quest", '?' },        .{ "commat", '@' },     .{ "bsol", '\\' },      .{ "Hat", '^' },       .{ "lowbar", '_' },
    .{ "grave", '`' },      .{ "vert", '|' },        .{ "excl", '!' },         .{ "Tab", 9 },          .{ "NewLine", 10 },     .{ "hyphen", 0x2010 }, .{ "triangle", 0x25B5 },
    .{ "utri", 0x25B5 },    .{ "utrif", 0x25B4 },    .{ "dtri", 0x25BF },      .{ "dtrif", 0x25BE },   .{ "ltri", 0x25C3 },    .{ "ltrif", 0x25C2 },  .{ "rtri", 0x25B9 },
    .{ "rtrif", 0x25B8 },   .{ "square", 0x25A1 },   .{ "blacksquare", 0x25AA }, .{ "cir", 0x25CB },   .{ "nearr", 0x2197 },   .{ "searr", 0x2198 },  .{ "nwarr", 0x2196 },
    .{ "swarr", 0x2199 },   .{ "map", 0x21A6 },      .{ "xrarr", 0x27F6 },     .{ "langle", 0x27E8 },  .{ "rangle", 0x27E9 },  .{ "male", 0x2642 },   .{ "female", 0x2640 },
    .{ "sung", 0x266A },    .{ "infintie", 0x29DD }, .{ "ZeroWidthSpace", 0x200B }, .{ "half", 0xBD }, .{ "copysr", 0x2117 },  .{ "incare", 0x2105 }, .{ "telrec", 0x2315 },
    .{ "AMP", '&' },        .{ "LT", '<' },          .{ "GT", '>' },           .{ "QUOT", '"' },       .{ "COPY", 0xA9 },      .{ "REG", 0xAE },      .{ "hamburger", 0x2630 },
};
fn named(name: []const u8) ?u32 {
    var lo: usize = 0;
    var hi: usize = entities.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, name, entities[mid].name)) {
            .eq => return entities[mid].cp,
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    for (more) |m| if (std.mem.eql(u8, m[0], name)) return m[1];
    return null;
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
