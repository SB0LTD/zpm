//! Style sheets: rules with nesting, layers and conditions, and selectors
//! matched against the tree. Values stay text here; `style.sig` reads them.
const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const Prop = @import("props.sig").Prop;
const propOf = @import("props.sig").propOf;
const Node = dom.Node;
const String = js.String;
const Arena = js.heap.Arena;
const List = js.heap.List;
pub const NONE: u32 = 0xFFFF_FFFF;
const Error = js.Error || error{OutOfMemory};

/// All work since `begin`: many elements times many rules can be too much
/// though no single question is.
threadlocal var work: u64 = 0;
threadlocal var most: u64 = std.math.maxInt(u62);
/// Elements that were counted among their brothers last, by their parent.
threadlocal var counted: [16]struct { n: ?*Node = null, i: i32 = 0 } = @splat(.{});
/// Before one look at the document, which must not change until the end.
pub fn begin(limit: u64) void {
    work = 0;
    most = limit;
    counted = @splat(.{});
}
pub fn did(n: usize) void {
    work += n;
}
/// The rest is to be left out.
pub fn spent() bool {
    return work > most;
}
pub const Decl = struct {
    prop: Prop,
    important: bool = false,
    /// Of a custom property, with its dashes.
    name: []const u8 = "",
    value: []const u8,
};
pub const Origin = enum(u8) { ua, author };
pub const Rule = struct {
    sel: u32,
    n_sel: u32,
    decls: u32,
    n_decls: u32,
    cond: u32,
    layer: u32,
    order: u32,
    origin: Origin,
    /// The shadow root whose sheet it stands in.
    tree: ?*Node = null,
};
pub const PseudoEl = enum(u8) { none, before, after, placeholder, marker, selection, backdrop, first_line, first_letter, file_button, scrollbar, thumb, track, range_thumb, range_track, progress_bar, progress_value, unknown };
pub const Selector = struct { parts: u32, n: u32, spec: u32, el: PseudoEl = .none, rule: u32 = 0, next: u32 = NONE,
    /// Reaches over the edge of a shadow tree: :host, ::slotted(), ::part().
    far: bool = false,
    /// Names that must stand above the element, as places in a `Names`.
    up: [4]u8 = @splat(0), n_up: u8 = 0 };
/// Which names stand above an element: a place for each, some shared.
pub const Names = [4]u64;
fn placeOf(s: *const String) u8 {
    return @truncate(((@intFromPtr(s) >> 4) *% 0x9E37_79B1) >> 16);
}
/// Rules inside rules, selectors inside selectors and brackets inside
/// brackets go this deep; what lies deeper is not valid.
const max_blocks = 32;
const max_lists = 16;
pub const max_brackets = 32;
/// Of the question whether an element fits a selector.
threadlocal var asked: u32 = 0;
threadlocal var steps: u32 = 0;
/// How a part hangs on the one to its left.
pub const Comb = enum(u8) { none, inside, child, next, later };
const Part = struct { from: u32, n: u32, comb: Comb };
const Op = enum(u8) {
    any,
    tag,
    id,
    class,
    attr,
    is,
    not,
    has,
    nth_child,
    nth_last_child,
    nth_of_type,
    nth_last_of_type,
    only_child,
    only_of_type,
    root,
    empty,
    hover,
    active,
    focus,
    focus_visible,
    focus_within,
    target,
    link,
    checked,
    disabled,
    enabled,
    required,
    optional,
    valid,
    invalid,
    placeholder_shown,
    read_only,
    read_write,
    indeterminate,
    default,
    open,
    modal,
    popped,
    lang,
    dir,
    scope,
    defined,
    host,
    host_context,
    slotted,
    part,
    in_range,
    out_of_range,
    never,
};
const Simple = struct {
    op: Op,
    name: ?*String = null,
    v: []const u8 = "",
    how: u8 = 0, // of attributes: 0 there, or = ~ | ^ $ *
    ci: bool = false,
    a: i32 = 0,
    b: i32 = 0,
    sel: u32 = 0,
    n_sel: u32 = 0,
};
const CondKind = enum { media, supports, container, never };
const Cond = struct { parent: u32, kind: CondKind, text: []const u8, ok: bool = true };
pub const Frame = struct { at: f32, decls: u32, n: u32 };
pub const Keyframes = struct { name: []const u8, from: u32, n: u32 };
pub const FontFace = struct { decls: u32, n: u32 };
pub const Registered = struct { name: []const u8, inherits: bool, initial: ?[]const u8 };

/// What selectors ask about besides the tree.
pub const State = struct {
    hover: ?*Node = null,
    active: ?*Node = null,
    focus: ?*Node = null,
    /// The focus came by the keyboard, or is in a field.
    focus_seen: bool = false,
    target: ?*String = null,
    scope: ?*Node = null,
    /// The shadow root whose rule is asked.
    tree: ?*Node = null,
};
pub const Media = struct {
    w: f32 = 800,
    h: f32 = 600,
    dpr: f32 = 1,
    dark: bool = false,
    still: bool = false, // prefers-reduced-motion
    print: bool = false,
    /// How large letters are.
    letters: f32 = 1,
};

pub const Css = struct {
    vm: *js.Vm,
    a: Arena = .{},
    /// Of the sheets before; styles still point into them.
    before: Arena = .{},
    rules: List(Rule) = .{},
    sels: List(Selector) = .{},
    parts: List(Part) = .{},
    simples: List(Simple) = .{},
    decls: List(Decl) = .{},
    conds: List(Cond) = .{},
    layers: List([]const u8) = .{},
    frames: List(Frame) = .{},
    keyframes: List(Keyframes) = .{},
    fonts: List(FontFace) = .{},
    registered: List(Registered) = .{},
    imports: List([]const u8) = .{},
    /// Whose sheet is read.
    tree: ?*Node = null,
    atoms: List(*String) = .{},
    /// Selectors by what their last part names; the rest.
    heads: [1024]u32 = @splat(NONE),
    rest: u32 = NONE,
    order: u32 = 0,
    origin: Origin = .ua,
    /// Pseudo-elements that some rule names.
    used: std.enums.EnumSet(PseudoEl) = .empty,
    /// Lists of selectors that are being read, one in the other.
    lists: u8 = 0,

    pub fn init(c: *Css, vm: *js.Vm) error{OutOfMemory}!void {
        c.* = .{ .vm = vm };
        for ([_]*Arena{ &c.a, &c.before }) |a| a.region = try js.heap.Region.reserve(256 << 20);
    }
    pub fn reset(c: *Css) void {
        const a = c.a;
        const b = c.before;
        c.* = .{ .vm = c.vm, .a = b, .before = a };
        c.a.reset();
    }
    pub fn trace(c: *const Css) void {
        for (c.atoms.slice()) |s| c.vm.heap.mark(@ptrCast(s));
    }
    fn atom(c: *Css, s: []const u8) Error!*String {
        const t = try js.strings.atom(c.vm, s);
        _ = try c.atoms.add(&c.a, t);
        return t;
    }

    // ── Sheets ──────────────────────────────────────────────────────────────

    const Ctx = struct { cond: u32 = NONE, layer: u32 = NONE, parent: ?[2]u32 = null, level: u8 = 0 };

    pub fn add(c: *Css, src: []const u8, origin: Origin) Error!void {
        c.origin = origin;
        const t = try c.tidy(src);
        try c.block(t, .{});
    }
    /// Without comments.
    pub fn tidy(c: *Css, src: []const u8) Error![]const u8 {
        return c.tidyIn(&c.a, src);
    }
    pub fn tidyIn(_: *Css, a: *Arena, src: []const u8) Error![]const u8 {
        if (std.mem.indexOf(u8, src, "/*") == null) return a.dupe(src);
        const out = try a.alloc(u8, src.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < src.len) {
            const ch = src[i];
            if (ch == '"' or ch == '\'') {
                const e = stringEnd(src, i);
                @memcpy(out[n..][0 .. e - i], src[i..e]);
                n += e - i;
                i = e;
            } else if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
                i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
                // (a comment also parts words)
                if (n > 0 and i < src.len and !isSpace(out[n - 1]) and isWord(src[i]) and isWord(out[n - 1])) {
                    out[n] = ' ';
                    n += 1;
                }
            } else {
                out[n] = ch;
                n += 1;
                i += 1;
            }
        }
        return out[0..n];
    }

    /// Rules (and, inside a rule, declarations) one after another.
    fn block(c: *Css, s: []const u8, ctx: Ctx) Error!void {
        if (ctx.level == max_blocks) return;
        var i: usize = 0;
        // Declarations between nested rules, taken together.
        var decls = c.decls.n;
        while (true) {
            i = skip(s, i);
            if (i >= s.len) break;
            if (s[i] == ';' or s[i] == '}') {
                i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "<!--")) {
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "-->")) {
                i += 3;
                continue;
            }
            const e = findAny(s, i, ";{}");
            const at = s[i] == '@';
            if (e >= s.len or s[e] != '{') {
                // Ends with ; : a declaration, or an at-rule without a block.
                const line = trim(s[i..e]);
                if (at) try c.atLine(line, ctx) else if (ctx.parent != null) try c.declaration(line);
                i = e + 1;
                continue;
            }
            if (!at and ctx.parent != null and looksLikeDecl(s[i..e])) {
                // a custom property whose value has braces
                const q = @min(s.len, closing(s, e) + 1);
                const z = findAny(s, q, ";}");
                try c.declaration(trim(s[i..z]));
                i = z + 1;
                continue;
            }
            const head = trim(s[i..e]);
            const close = closing(s, e);
            const inner = s[e + 1 .. close];
            i = @min(s.len, close + 1);
            if (ctx.parent) |p| {
                try c.flush(p, decls, ctx);
                if (at) try c.atBlock(head, inner, ctx) else try c.rule(head, inner, ctx);
                decls = c.decls.n;
            } else if (at) try c.atBlock(head, inner, ctx) else try c.rule(head, inner, ctx);
        }
        if (ctx.parent) |p| try c.flush(p, decls, ctx);
    }
    fn flush(c: *Css, sel: [2]u32, from_: u32, ctx: Ctx) Error!void {
        const n = c.decls.n - from_;
        if (n == 0) return;
        const r = try c.rules.add(&c.a, .{ .sel = sel[0], .n_sel = sel[1], .decls = from_, .n_decls = n, .cond = ctx.cond, .layer = ctx.layer, .order = c.order, .origin = c.origin, .tree = c.tree });
        c.order += 1;
        for (sel[0]..sel[0] + sel[1]) |k| {
            // One selector serves several rules when others are nested in it.
            var x = c.sels.items[k];
            if (x.rule != 0) {
                const m = try c.sels.add(&c.a, x);
                try c.index(m, r);
                continue;
            }
            x.rule = 0;
            try c.index(@intCast(k), r);
        }
    }
    fn index(c: *Css, k: u32, r: u32) Error!void {
        const x = &c.sels.items[k];
        x.rule = r + 1;
        c.used.insert(x.el);
        if (x.n == 0) return;
        const last = c.parts.items[x.parts];
        var key: ?*String = null;
        var rank: u8 = 0;
        const l = c.simples.items[last.from..][0..last.n];
        if (!x.far) for (l) |q| {
            const k2: u8 = switch (q.op) {
                .id => 3,
                .class => 2,
                .tag => 1,
                else => 0,
            };
            if (k2 > rank) {
                rank = k2;
                key = q.name;
            }
        };
        const h = if (key) |s| &c.heads[slot(s)] else &c.rest;
        x.next = h.*;
        h.* = k;
    }
    fn reaches(c: *const Css, l: []const Simple) bool {
        for (l) |q| switch (q.op) {
            .host, .host_context, .slotted, .part => return true,
            .is => for (c.sels.items[q.sel..][0..q.n_sel]) |s| if (s.far) return true,
            else => {},
        };
        return false;
    }
    fn slot(s: *const String) usize {
        return (((@intFromPtr(s) >> 4) *% 0x9E37_79B1) >> 8) & 1023;
    }

    fn rule(c: *Css, head: []const u8, inner: []const u8, ctx: Ctx) Error!void {
        const list = try c.selectors(head, ctx.parent) orelse return;
        var k = ctx;
        k.level += 1;
        k.parent = list;
        try c.block(inner, k);
    }
    fn atLine(c: *Css, line: []const u8, ctx: Ctx) Error!void {
        const name = word(line);
        const rest = trim(line[name.len..]);
        if (is(name, "@layer")) {
            var it = std.mem.splitScalar(u8, rest, ',');
            while (it.next()) |x| _ = try c.layerOf(trim(x), ctx.layer);
        } else if (is(name, "@import")) {
            _ = try c.imports.add(&c.a, rest);
        }
    }
    fn layerOf(c: *Css, name: []const u8, parent: u32) Error!u32 {
        var full = name;
        if (parent != NONE) full = try c.join(&.{ c.layers.items[parent], ".", name });
        if (name.len > 0) for (c.layers.slice(), 0..) |x, i| if (std.mem.eql(u8, x, full)) return @intCast(i);
        return c.layers.add(&c.a, full);
    }
    fn join(c: *Css, parts: []const []const u8) Error![]const u8 {
        var n: usize = 0;
        for (parts) |p| n += p.len;
        const out = try c.a.alloc(u8, n);
        n = 0;
        for (parts) |p| {
            @memcpy(out[n..][0..p.len], p);
            n += p.len;
        }
        return out;
    }
    fn atBlock(c: *Css, head: []const u8, inner: []const u8, ctx: Ctx) Error!void {
        const name = word(head);
        const rest = trim(head[name.len..]);
        var k = ctx;
        k.level += 1;
        if (is(name, "@media") or is(name, "@supports") or is(name, "@container")) {
            const kind: CondKind = if (is(name, "@media")) .media else if (is(name, "@supports")) .supports else .container;
            k.cond = try c.conds.add(&c.a, .{ .parent = ctx.cond, .kind = kind, .text = rest });
            return c.block(inner, k);
        }
        if (is(name, "@layer")) {
            k.layer = try c.layerOf(rest, ctx.layer);
            return c.block(inner, k);
        }
        if (is(name, "@keyframes") or is(name, "@-webkit-keyframes")) return c.keyframe(unquote(rest), inner);
        if (is(name, "@font-face")) {
            const from_ = c.decls.n;
            try c.declarations(inner);
            _ = try c.fonts.add(&c.a, .{ .decls = from_, .n = c.decls.n - from_ });
            return;
        }
        if (is(name, "@property")) {
            var r = Registered{ .name = rest, .inherits = true, .initial = null };
            var it = Decls{ .s = inner };
            while (it.next()) |d| {
                if (is(d.name, "inherits")) r.inherits = is(d.value, "true");
                if (is(d.name, "initial-value")) r.initial = d.value;
            }
            _ = try c.registered.add(&c.a, r);
            return;
        }
        if (is(name, "@scope") or is(name, "@starting-style")) return;
    }
    fn keyframe(c: *Css, name: []const u8, inner: []const u8) Error!void {
        const from_ = c.frames.n;
        var i: usize = 0;
        while (true) {
            i = skip(inner, i);
            if (i >= inner.len) break;
            const e = findAny(inner, i, "{");
            if (e >= inner.len) break;
            const close = closing(inner, e);
            const d = c.decls.n;
            try c.declarations(inner[e + 1 .. close]);
            var it = std.mem.splitScalar(u8, inner[i..e], ',');
            while (it.next()) |x| {
                const w = trim(x);
                const at: f32 = if (is(w, "from")) 0 else if (is(w, "to")) 1 else if (js.strings.decimalPrefix(w)) |v| @floatCast(v.x / 100) else continue;
                _ = try c.frames.add(&c.a, .{ .at = at, .decls = d, .n = c.decls.n - d });
            }
            i = close + 1;
        }
        const l = c.frames.items[from_..c.frames.n];
        std.mem.sort(Frame, l, {}, struct {
            fn less(_: void, x: Frame, y: Frame) bool {
                return x.at < y.at;
            }
        }.less);
        _ = try c.keyframes.add(&c.a, .{ .name = name, .from = from_, .n = c.frames.n - from_ });
    }
    /// The last of its name counts.
    pub fn framesOf(c: *const Css, name: []const u8) ?[]Frame {
        var i = c.keyframes.n;
        while (i > 0) {
            i -= 1;
            const k = c.keyframes.items[i];
            if (std.mem.eql(u8, k.name, name)) return c.frames.items[k.from..][0..k.n];
        }
        return null;
    }
    fn declarations(c: *Css, s: []const u8) Error!void {
        var it = Decls{ .s = s };
        while (it.next()) |d| try c.declAdd(d);
    }
    fn declaration(c: *Css, line: []const u8) Error!void {
        if (split(line)) |d| try c.declAdd(d);
    }
    fn declAdd(c: *Css, d: Raw) Error!void {
        _ = try c.decls.add(&c.a, toDecl(d) orelse return);
    }

    // ── Conditions ──────────────────────────────────────────────────────────

    /// Which conditions hold now.
    pub fn check(c: *Css, m: Media) void {
        for (c.conds.slice()) |*x| {
            x.ok = (x.parent == NONE or c.conds.items[x.parent].ok) and switch (x.kind) {
                .media => mediaList(x.text, m),
                .supports => supports(x.text),
                // Asked of the window, not of the container; said in the notes.
                .container => mediaCond(containerQuery(x.text), m, 0),
                .never => false,
            };
        }
    }
    pub fn holds(c: *const Css, cond: u32) bool {
        return cond == NONE or c.conds.items[cond].ok;
    }

    // ── Selectors ───────────────────────────────────────────────────────────

    /// A list of selectors as [first, count]; null when one is wrong.
    pub fn selectors(c: *Css, s: []const u8, parent: ?[2]u32) Error!?[2]u32 {
        if (c.lists == max_lists) return null;
        c.lists += 1;
        defer c.lists -= 1;
        var tmp: [128]Selector = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (true) {
            const e = findAny(s, i, ",");
            const t = trim(s[i..e]);
            if (t.len == 0) return null;
            if (n == tmp.len) break;
            tmp[n] = try c.selector(t, parent) orelse return null;
            n += 1;
            if (e >= s.len) break;
            i = e + 1;
        }
        const from_ = c.sels.n;
        for (tmp[0..n]) |x| _ = try c.sels.add(&c.a, x);
        return .{ from_, @intCast(n) };
    }
    fn selector(c: *Css, s0: []const u8, parent: ?[2]u32) Error!?Selector {
        var parts: [32]Part = undefined;
        var n: usize = 0;
        var spec: u32 = 0;
        var el = PseudoEl.none;
        var s = s0;
        var comb = Comb.none;
        var i: usize = 0;
        // Nested ones without & stand inside their parent.
        if (parent != null) {
            const lead = s[0] == '>' or s[0] == '+' or s[0] == '~';
            if (lead or findAny(s, 0, "&") >= s.len) {
                const f = c.simples.n;
                spec +|= c.maxSpec(parent.?);
                _ = try c.simples.add(&c.a, .{ .op = .is, .sel = parent.?[0], .n_sel = parent.?[1] });
                parts[0] = .{ .from = f, .n = 1, .comb = .none };
                n = 1;
                comb = .inside;
            }
        } else if (s[0] == '>' or s[0] == '+' or s[0] == '~') {
            // Relative, of :has()
            const f = c.simples.n;
            _ = try c.simples.add(&c.a, .{ .op = .scope });
            parts[0] = .{ .from = f, .n = 1, .comb = .none };
            n = 1;
        }
        while (i < s.len) {
            const ws = i;
            i = skip(s, i);
            if (i >= s.len) break;
            switch (s[i]) {
                '>', '+', '~' => |q| {
                    comb = if (q == '>') .child else if (q == '+') .next else .later;
                    i = skip(s, i + 1);
                    if (i >= s.len) return null;
                },
                else => if (n > 0 and i > ws) {
                    comb = .inside;
                } else if (n > 0 and comb == .none) {
                    return null;
                },
            }
            if (n == parts.len) return null;
            const f = c.simples.n;
            // (parts made by nested selectors come first: gather here)
            var list: [24]Simple = undefined;
            var k: usize = 0;
            const start = i;
            while (i < s.len) {
                if (k == list.len) return null;
                switch (s[i]) {
                    '*' => {
                        i += 1;
                        list[k] = .{ .op = .any };
                        k += 1;
                    },
                    '&' => {
                        i += 1;
                        if (parent) |p| {
                            list[k] = .{ .op = .is, .sel = p[0], .n_sel = p[1] };
                            spec +|= c.maxSpec(p);
                        } else list[k] = .{ .op = .scope };
                        k += 1;
                    },
                    '#', '.' => |q| {
                        i += 1;
                        var b: [200]u8 = undefined;
                        const w = ident(s, &i, &b) orelse return null;
                        list[k] = .{ .op = if (q == '#') .id else .class, .name = try c.atom(w) };
                        k += 1;
                        spec +|= if (q == '#') 0x10000 else 0x100;
                    },
                    '[' => {
                        const e = closing(s, i);
                        list[k] = try c.attribute(s[i + 1 .. e]) orelse return null;
                        k += 1;
                        spec +|= 0x100;
                        i = @min(s.len, e + 1);
                    },
                    ':' => {
                        i += 1;
                        const double = i < s.len and s[i] == ':';
                        if (double) i += 1;
                        var b: [200]u8 = undefined;
                        const w = ident(s, &i, &b) orelse return null;
                        var args: ?[]const u8 = null;
                        if (i < s.len and s[i] == '(') {
                            const e = closing(s, i);
                            args = trim(s[i + 1 .. e]);
                            i = @min(s.len, e + 1);
                        }
                        if (pseudoEl(w, double)) |x| {
                            el = x;
                            spec +|= 1;
                            continue;
                        }
                        if (double and !is(w, "slotted") and !is(w, "part")) return null;
                        list[k] = try c.pseudo(w, args, parent, &spec) orelse return null;
                        k += 1;
                    },
                    ' ', '\t', '\n', '\r', '\x0c', '>', '+', '~' => break,
                    else => {
                        if (i != start) return null;
                        var b: [200]u8 = undefined;
                        var w = ident(s, &i, &b) orelse return null;
                        if (i < s.len and s[i] == '|') return null;
                        const known = dom.tagOf(w) != .other;
                        var lb: [200]u8 = undefined;
                        if (!known) w = loweredInto(&lb, w);
                        list[k] = .{ .op = .tag, .name = try c.atom(w) };
                        k += 1;
                        spec +|= 1;
                    },
                }
            }
            if (i == start) return null;
            const from_ = c.simples.n;
            _ = f;
            for (list[0..k]) |x| _ = try c.simples.add(&c.a, x);
            parts[n] = .{ .from = from_, .n = @intCast(k), .comb = comb };
            n += 1;
            comb = .none;
        }
        if (n == 0) return null;
        const from_ = c.parts.n;
        var k = n;
        while (k > 0) {
            k -= 1;
            _ = try c.parts.add(&c.a, parts[k]);
        }
        var r = Selector{ .parts = from_, .n = @intCast(n), .spec = spec, .el = el };
        const last = parts[n - 1];
        r.far = c.reaches(c.simples.items[last.from..][0..last.n]);
        for ([_]bool{ false, true }) |tags| for (1..n) |j| {
            if (parts[j].comb != .child and parts[j].comb != .inside) continue;
            for (c.simples.items[parts[j - 1].from..][0..parts[j - 1].n]) |q| {
                if (r.n_up == r.up.len or ((q.op != .tag and q.op != .class) and q.op != .id) or (q.op == .tag) != tags) continue;
                r.up[r.n_up] = placeOf(q.name.?);
                r.n_up += 1;
            }
        };
        return r;
    }
    fn maxSpec(c: *const Css, l: [2]u32) u32 {
        var m: u32 = 0;
        for (c.sels.items[l[0]..][0..l[1]]) |x| m = @max(m, x.spec);
        return m;
    }
    fn attribute(c: *Css, s0: []const u8) Error!?Simple {
        const s = trim(s0);
        var i: usize = 0;
        while (i < s.len and std.mem.indexOfScalar(u8, "=~|^$* \t\n", s[i]) == null) i += 1;
        if (i == 0) return null;
        var lb: [128]u8 = undefined;
        if (i > lb.len) return null;
        var r = Simple{ .op = .attr, .name = try c.atom(loweredInto(&lb, s[0..i])) };
        i = skip(s, i);
        if (i >= s.len) return r;
        r.how = s[i];
        i += 1;
        if (r.how != '=') {
            if (i >= s.len or s[i] != '=') return null;
            i += 1;
        }
        i = skip(s, i);
        if (i >= s.len) return null;
        if (s[i] == '"' or s[i] == '\'') {
            const e = stringEnd(s, i);
            r.v = s[i + 1 .. @max(i + 1, e - 1)];
            i = e;
        } else {
            const f = i;
            while (i < s.len and !isSpace(s[i])) i += 1;
            r.v = s[f..i];
        }
        const flag = trim(s[i..]);
        r.ci = is(flag, "i") or r.name.?.chars().is("type");
        return r;
    }
    fn pseudo(c: *Css, w: []const u8, args: ?[]const u8, parent: ?[2]u32, spec: *u32) Error!?Simple {
        const a = args orelse "";
        if (is(w, "is") or is(w, "where") or is(w, "not") or is(w, "has") or is(w, "matches") or is(w, "-webkit-any")) {
            if (a.len == 0) return null;
            // Wrong ones in :is() are passed over, one by one.
            const has = is(w, "has");
            const l = try c.selectors(a, if (has) null else parent) orelse return if (is(w, "is") or is(w, "where")) Simple{ .op = .never } else null;
            if (!is(w, "where")) spec.* +|= c.maxSpec(l);
            return .{ .op = if (is(w, "not")) .not else if (has) .has else .is, .sel = l[0], .n_sel = l[1] };
        }
        spec.* +|= 0x100;
        if (is(w, "part")) return .{ .op = .part, .v = a };
        if (is(w, "host") or is(w, "host-context") or is(w, "slotted")) {
            const op: Op = if (is(w, "host")) .host else if (is(w, "slotted")) .slotted else .host_context;
            if (a.len == 0) return if (op == .host) Simple{ .op = .host } else null;
            const l = try c.selectors(a, null) orelse return null;
            spec.* +|= c.maxSpec(l);
            return .{ .op = op, .sel = l[0], .n_sel = l[1] };
        }
        const nth = [_]struct { []const u8, Op }{ .{ "nth-child", .nth_child }, .{ "nth-last-child", .nth_last_child }, .{ "nth-of-type", .nth_of_type }, .{ "nth-last-of-type", .nth_last_of_type } };
        for (nth) |q| if (is(w, q[0])) {
            var of: ?[2]u32 = null;
            var t = a;
            if (std.mem.indexOf(u8, a, " of ")) |at| {
                t = trim(a[0..at]);
                of = try c.selectors(trim(a[at + 4 ..]), parent) orelse return null;
            }
            const ab = anb(t) orelse return null;
            return .{ .op = q[1], .a = ab[0], .b = ab[1], .sel = if (of) |x| x[0] else 0, .n_sel = if (of) |x| x[1] else 0 };
        };
        if (is(w, "first-child")) return .{ .op = .nth_child, .b = 1 };
        if (is(w, "last-child")) return .{ .op = .nth_last_child, .b = 1 };
        if (is(w, "first-of-type")) return .{ .op = .nth_of_type, .b = 1 };
        if (is(w, "last-of-type")) return .{ .op = .nth_last_of_type, .b = 1 };
        if (is(w, "lang")) return .{ .op = .lang, .v = unquote(a) };
        if (is(w, "dir")) return .{ .op = .dir, .v = a };
        if (is(w, "any-link")) return .{ .op = .link };
        if (is(w, "visited")) return .{ .op = .never };
        if (is(w, "user-invalid")) return .{ .op = .invalid };
        if (is(w, "user-valid")) return .{ .op = .valid };
        if (is(w, "popover-open")) return .{ .op = .popped };
        if (is(w, "fullscreen") or is(w, "autofill") or is(w, "-webkit-autofill")) return .{ .op = .never };
        var b: [40]u8 = undefined;
        if (w.len > b.len) return null;
        for (w, b[0..w.len]) |x, *o| o.* = if (x == '-') '_' else std.ascii.toLower(x);
        const op = std.meta.stringToEnum(Op, b[0..w.len]) orelse return null;
        return switch (op) {
            .any, .tag, .id, .class, .attr, .never, .popped, .host_context, .slotted, .part => null,
            else => .{ .op = op },
        };
    }

    // ── Matching ────────────────────────────────────────────────────────────

    pub fn matchesAny(c: *const Css, l: [2]u32, n: *Node, st: *const State) bool {
        for (c.sels.items[l[0]..][0..l[1]]) |s| if (s.el == .none and c.matches(s, n, st)) return true;
        return false;
    }
    pub fn matches(c: *const Css, s: Selector, n: *Node, st: *const State) bool {
        if (s.n == 0 or asked == 200) return false;
        if (asked == 0) steps = 0;
        asked += 1;
        defer {
            asked -= 1;
            if (asked == 0) work += steps;
        }
        return c.from(c.parts.items[s.parts..][0..s.n], n, st) == .yes;
    }
    /// The names of all that n stands in.
    pub fn namesAbove(n: *Node) Names {
        var r: Names = @splat(0);
        var u = n.parent;
        while (u) |x| : (u = if (x.is.shadow) x.content else x.parent) {
            if (x.kind != .element) continue;
            mark(&r, x.name.?);
            if (x.id) |s| mark(&r, s);
            for (x.classList()) |s| mark(&r, s);
        }
        return r;
    }
    fn mark(r: *Names, s: *const String) void {
        const k = placeOf(s);
        r[k >> 6] |= @as(u64, 1) << @as(u6, @truncate(k));
    }
    /// False: a name that the selector wants above is not there.
    pub fn mayFit(s: *const Selector, above: *const Names) bool {
        if (s.far) return true;
        for (s.up[0..s.n_up]) |k| if ((above[k >> 6] >> @as(u6, @truncate(k))) & 1 == 0) return false;
        return true;
    }
    /// Why an element does not fit tells which others need not be asked:
    /// `brothers`: none before it either, `never`: nothing above it either.
    const Fit = enum { yes, no, brothers, never };
    fn from(c: *const Css, parts: []const Part, n0: *Node, st: *const State) Fit {
        steps += 1;
        if (steps > 1_000_000) return .never;
        const p = parts[0];
        const l = c.simples.items[p.from..][0..p.n];
        var n = n0;
        // The rest of the part is about the slot, or the element with the tree.
        for (l) |*q| switch (q.op) {
            .slotted => {
                if (!c.matchesAny(.{ q.sel, q.n_sel }, n, st)) return .no;
                n = n.slotOf() orelse return .no;
                if (n.root() != st.tree) return .no;
            },
            .part => {
                if (!attrFits(attrOf(n, "part") orelse return .no, q.v, '~', false)) return .no;
                const r = n.root();
                if (!r.is.shadow) return .no;
                n = r.content.?;
            },
            else => {},
        };
        if (st.tree != null and n.shade == st.tree) {
            // (from inside, the element is there for :host alone)
            for (l) |q| {
                if (q.op == .host or q.op == .host_context or q.op == .is) break;
            } else return .no;
        }
        for (l) |*q| if (!c.one(q, n, st)) return .no;
        if (parts.len == 1) return .yes;
        const rest = parts[1..];
        switch (p.comb) {
            .none => return .no,
            .child => return c.from(rest, parentEl(n, st) orelse return .never, st),
            .inside => {
                var u = parentEl(n, st);
                while (u) |x| : (u = parentEl(x, st)) {
                    const r = c.from(rest, x, st);
                    if (r == .yes or r == .never) return r;
                }
                return .never;
            },
            .next => return c.from(rest, n.prevEl() orelse return .brothers, st),
            .later => {
                var u = n.prevEl();
                while (u) |x| : (u = x.prevEl()) {
                    const r = c.from(rest, x, st);
                    if (r != .no) return r;
                }
                return .brothers;
            },
        }
    }
    fn attrOf(n: *const Node, name: []const u8) ?[]const u8 {
        const S = struct {
            threadlocal var b: [512]u8 = undefined;
        };
        return n.attrText(name, &S.b);
    }
    fn parentEl(n: *Node, st: *const State) ?*Node {
        if (st.tree != null and n.shade == st.tree) return null;
        const p = n.parent orelse return null;
        if (p.is.shadow and p == st.tree) return p.content;
        return if (p.kind == .element) p else null;
    }
    fn one(c: *const Css, q: *const Simple, n: *Node, st: *const State) bool {
        return switch (q.op) {
            .any => true,
            .tag => n.name == q.name,
            .id => n.id == q.name,
            .class => for (n.classList()) |x| {
                if (x == q.name) break true;
            } else false,
            .attr => hasAttr(q, n),
            .is => c.matchesAny(.{ q.sel, q.n_sel }, n, st),
            .not => !c.matchesAny(.{ q.sel, q.n_sel }, n, st),
            .has => c.hasInside(q, n, st),
            .nth_child, .nth_last_child, .nth_of_type, .nth_last_of_type => {
                const back = q.op == .nth_last_child or q.op == .nth_last_of_type;
                const typed = q.op == .nth_of_type or q.op == .nth_last_of_type;
                if (q.n_sel > 0 and !c.matchesAny(.{ q.sel, q.n_sel }, n, st)) return false;
                if (n.parent == null) return false;
                var i: i32 = 1;
                var x = if (back) n.nextEl() else n.prevEl();
                // One after the other is asked: the number before it is known.
                const plain = q.op == .nth_child and q.n_sel == 0;
                const last = &counted[(@intFromPtr(n.parent.?) >> 6) & 15];
                if (plain and last.n == n) {
                    i = last.i;
                    x = null;
                }
                defer if (plain) {
                    last.* = .{ .n = n, .i = i };
                };
                while (x) |y| : (x = if (back) y.nextEl() else y.prevEl()) {
                    if (plain and last.n == y) {
                        i += last.i;
                        break;
                    }
                    steps += 1;
                    if (steps > 1_000_000) return false;
                    if (typed and y.name != n.name) continue;
                    if (q.n_sel > 0 and !c.matchesAny(.{ q.sel, q.n_sel }, y, st)) continue;
                    i += 1;
                }
                if (q.a == 0) return i == q.b;
                const d = i - q.b;
                return @rem(d, q.a) == 0 and @divTrunc(d, q.a) >= 0;
            },
            .only_child => n.nextEl() == null and n.prevEl() == null,
            .only_of_type => {
                var x = if (n.parent) |p| p.first else null;
                while (x) |y| : (x = y.next) if (y != n and y.kind == .element and y.name == n.name) return false;
                return true;
            },
            .root => if (n.parent) |p| p.kind == .document else false,
            .empty => {
                var x = n.first;
                while (x) |y| : (x = y.next) if (y.kind == .element or (y.kind == .text and y.data.?.len > 0)) return false;
                return true;
            },
            .hover => n.containsSeen(st.hover),
            .active => n.containsSeen(st.active),
            .focus => st.focus == n,
            .focus_visible => st.focus == n and st.focus_seen,
            .focus_within => n.containsSeen(st.focus),
            .target => st.target != null and n.id == st.target,
            .link => (n.isEl(.a) or n.isEl(.area)) and n.has("href"),
            .checked => if (n.isEl(.option)) n.is.selected else n.isEl(.input) and n.is.checked,
            .disabled => isDisabled(n),
            .enabled => isField(n) and !isDisabled(n),
            .required => isField(n) and n.has("required"),
            .optional => isField(n) and !n.has("required"),
            .valid => isField(n) and @import("forms.sig").problem(n) == null,
            .invalid, .out_of_range => isField(n) and @import("forms.sig").problem(n) != null,
            .in_range => isField(n) and @import("forms.sig").problem(n) == null,
            .placeholder_shown => n.has("placeholder") and (n.data == null or n.data.?.len == 0),
            .read_only => !canEdit(n),
            .read_write => canEdit(n),
            .indeterminate => n.is.mixed or (n.isEl(.progress) and !n.has("value")),
            .default => n.has("checked") or n.has("selected"),
            .open => n.has("open"),
            .modal => n.is.modal,
            .popped => n.has("data-popover-open"),
            .lang => {
                var x: ?*Node = n;
                while (x) |y| : (x = y.parent) {
                    var b: [32]u8 = undefined;
                    if (y.attrText("lang", &b)) |l| return attrFits(l, q.v, '|', true);
                }
                return false;
            },
            .dir => {
                var x: ?*Node = n;
                while (x) |y| : (x = y.parent) {
                    var b: [8]u8 = undefined;
                    if (y.attrText("dir", &b)) |l| return is(l, q.v);
                }
                return is(q.v, "ltr");
            },
            .scope => if (st.scope) |x| x == n else if (n.parent) |p| p.kind == .document else true,
            .defined, .slotted, .part => true,
            .host => st.tree != null and n.shade == st.tree and (q.n_sel == 0 or c.outside(q, n, st)),
            .host_context => {
                if (st.tree == null or n.shade != st.tree) return false;
                var x: ?*Node = n;
                while (x) |y| : (x = y.over()) if (y.kind == .element and c.outside(q, y, st)) return true;
                return false;
            },
            .never => false,
        };
    }
    /// (apart, so that the frames of nested questions stay small)
    noinline fn hasAttr(q: *const Simple, n: *const Node) bool {
        const v = (n.attrAtom(q.name.?) orelse return false).chars();
        if (q.how == 0) return true;
        var b: [2048]u8 = undefined;
        return attrFits(js.strings.toUtf8(v, &b), q.v, q.how, q.ci);
    }
    fn outside(c: *const Css, q: *const Simple, n: *Node, st0: *const State) bool {
        var st = st0.*;
        st.tree = null;
        return c.matchesAny(.{ q.sel, q.n_sel }, n, &st);
    }
    fn hasInside(c: *const Css, q: *const Simple, n: *Node, st0: *const State) bool {
        var st = st0.*;
        st.scope = n;
        for (c.sels.items[q.sel..][0..q.n_sel]) |s| {
            // Behind + and ~ the ones to look at are the brothers.
            const parts = c.parts.items[s.parts..][0..s.n];
            const lead = if (parts.len > 1) parts[parts.len - 2].comb else .inside;
            const relative = c.simples.items[parts[parts.len - 1].from].op == .scope;
            if (relative and (lead == .next or lead == .later)) {
                var x = n.nextEl();
                while (x) |y| : (x = y.nextEl()) {
                    var z: ?*Node = y;
                    while (z) |w| : (z = w.after(y)) if (w.kind == .element and c.matches(s, w, &st)) return true;
                }
                continue;
            }
            var x = n.after(n);
            while (x) |y| : (x = y.after(n)) if (y.kind == .element and c.matches(s, y, &st)) return true;
        }
        return false;
    }

    /// Calls f(ctx, selector) for each selector that may match n.
    pub fn candidates(c: *const Css, n: *Node, ctx: anytype, f: fn (@TypeOf(ctx), *const Selector) Error!void) Error!void {
        try c.chain(c.rest, ctx, f);
        try c.chain(c.heads[slot(n.name.?)], ctx, f);
        if (n.id) |i| if (slot(i) != slot(n.name.?)) try c.chain(c.heads[slot(i)], ctx, f);
        const l = n.classList();
        next: for (l, 0..) |x, k| {
            const h = slot(x);
            if (h == slot(n.name.?) or (n.id != null and h == slot(n.id.?))) continue;
            for (l[0..k]) |y| if (slot(y) == h) continue :next;
            try c.chain(c.heads[h], ctx, f);
        }
    }
    fn chain(c: *const Css, head: u32, ctx: anytype, f: fn (@TypeOf(ctx), *const Selector) Error!void) Error!void {
        var k = head;
        while (k != NONE and work < 4 * most) : (k = c.sels.items[k].next) {
            work += 1;
            try f(ctx, &c.sels.items[k]);
        }
    }
};

pub fn isField(n: *const Node) bool {
    return n.kind == .element and switch (n.tag) {
        .input, .select, .textarea, .button => true,
        else => false,
    };
}
pub fn isDisabled(n: *const Node) bool {
    if (n.kind != .element) return false;
    switch (n.tag) {
        .input, .select, .textarea, .button, .option, .optgroup, .fieldset => {},
        else => return false,
    }
    if (n.has("disabled")) return true;
    var p = n.parent;
    while (p) |x| : (p = x.parent) {
        if (x.isEl(.fieldset) and x.has("disabled")) {
            const l = x.firstEl();
            return !(l != null and l.?.isEl(.legend) and l.?.contains(n));
        }
        if (n.tag == .option and x.isEl(.optgroup) and x.has("disabled")) return true;
    }
    return false;
}
pub fn canEdit(n: *const Node) bool {
    if (n.isEl(.textarea) or n.isEl(.input)) return !n.has("readonly") and !isDisabled(n);
    var x: ?*const Node = n;
    while (x) |y| : (x = y.parent) if (y.attr("contenteditable")) |v| return !v.chars().is("false");
    return false;
}

fn attrFits(t: []const u8, v: []const u8, how: u8, ci: bool) bool {
    const eq = struct {
        fn f(a: []const u8, b: []const u8, i: bool) bool {
            return if (i) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
        }
    }.f;
    switch (how) {
        '=' => return eq(t, v, ci),
        '~' => {
            var it = std.mem.tokenizeAny(u8, t, " \t\n\r");
            while (it.next()) |x| if (eq(x, v, ci)) return true;
            return false;
        },
        '|' => return eq(t, v, ci) or (t.len > v.len and t[v.len] == '-' and eq(t[0..v.len], v, ci)),
        '^' => return v.len > 0 and t.len >= v.len and eq(t[0..v.len], v, ci),
        '$' => return v.len > 0 and t.len >= v.len and eq(t[t.len - v.len ..], v, ci),
        '*' => {
            if (v.len == 0 or t.len < v.len) return false;
            for (0..t.len - v.len + 1) |i| if (eq(t[i..][0..v.len], v, ci)) return true;
            return false;
        },
        else => return false,
    }
}

fn pseudoEl(w: []const u8, double: bool) ?PseudoEl {
    const list = [_]struct { []const u8, PseudoEl }{
        .{ "before", .before },                                .{ "after", .after },                                .{ "first-line", .first_line },
        .{ "first-letter", .first_letter },                    .{ "placeholder", .placeholder },                    .{ "-webkit-input-placeholder", .placeholder },
        .{ "-moz-placeholder", .placeholder },                 .{ "marker", .marker },                              .{ "selection", .selection },
        .{ "-moz-selection", .selection },                     .{ "backdrop", .backdrop },                          .{ "file-selector-button", .file_button },
        .{ "-webkit-scrollbar", .scrollbar },                  .{ "-webkit-scrollbar-thumb", .thumb },              .{ "-webkit-scrollbar-track", .track },
        .{ "-webkit-slider-thumb", .range_thumb },             .{ "-moz-range-thumb", .unknown },                   .{ "-webkit-slider-runnable-track", .range_track },
        .{ "-moz-range-track", .unknown },                     .{ "-webkit-progress-bar", .progress_bar },          .{ "-webkit-progress-value", .progress_value },
        .{ "-webkit-details-marker", .marker },
    };
    for (list, 0..) |x, i| if (is(w, x[0])) return if (double or i < 4) x[1] else null;
    // (unknown ones of -webkit- are allowed, and match nothing)
    if (double and std.mem.startsWith(u8, w, "-webkit-")) return .unknown;
    return null;
}
fn anb(s0: []const u8) ?[2]i32 {
    var b: [40]u8 = undefined;
    var n: usize = 0;
    for (s0) |ch| if (!isSpace(ch)) {
        if (n == b.len) return null;
        b[n] = std.ascii.toLower(ch);
        n += 1;
    };
    const s = b[0..n];
    if (std.mem.eql(u8, s, "odd")) return .{ 2, 1 };
    if (std.mem.eql(u8, s, "even")) return .{ 2, 0 };
    const at = std.mem.indexOfScalar(u8, s, 'n') orelse return .{ 0, std.fmt.parseInt(i32, s, 10) catch return null };
    const l = s[0..at];
    const a: i32 = if (l.len == 0 or std.mem.eql(u8, l, "+")) 1 else if (std.mem.eql(u8, l, "-")) -1 else std.fmt.parseInt(i32, l, 10) catch return null;
    return .{ a, if (at + 1 == n) 0 else std.fmt.parseInt(i32, s[at + 1 ..], 10) catch return null };
}

// ── Media ───────────────────────────────────────────────────────────────────

pub fn mediaList(s: []const u8, m: Media) bool {
    if (trim(s).len == 0) return true;
    var i: usize = 0;
    while (i <= s.len) {
        const e = findAny(s, i, ",");
        if (mediaCond(trim(s[i..e]), m, 0)) return true;
        i = e + 1;
    }
    return false;
}
fn containerQuery(s: []const u8) []const u8 {
    // The name in front is passed over.
    const at = std.mem.indexOfScalar(u8, s, '(') orelse return s;
    return s[at..];
}
fn mediaCond(s0: []const u8, m: Media, depth: u32) bool {
    if (depth == max_brackets) return false;
    var s = trim(s0);
    var not = false;
    if (startsWord(s, "not")) {
        not = true;
        s = trim(s[3..]);
    } else if (startsWord(s, "only")) s = trim(s[4..]);
    var r = true;
    var any = false;
    var first = true;
    var i: usize = 0;
    while (i < s.len) {
        i = skip(s, i);
        if (i >= s.len) break;
        var v = true;
        if (s[i] == '(') {
            const e = closing(s, i);
            const in = trim(s[i + 1 .. e]);
            v = if (in.len > 0 and (in[0] == '(' or startsWord(in, "not"))) mediaCond(in, m, depth + 1) else feature(in, m);
            i = @min(s.len, e + 1);
        } else {
            const w = word(s[i..]);
            if (w.len == 0) return false;
            i += w.len;
            if (is(w, "and")) continue;
            if (is(w, "or")) {
                any = true;
                continue;
            }
            if (is(w, "not")) {
                i = skip(s, i);
                if (i < s.len and s[i] == '(') {
                    const e = closing(s, i);
                    v = !mediaCond(s[i .. @min(s.len, e + 1)], m, depth + 1);
                    i = @min(s.len, e + 1);
                }
            } else v = is(w, "all") or (is(w, "screen") and !m.print) or (is(w, "print") and m.print);
        }
        if (first) r = v else if (any) r = r or v else r = r and v;
        first = false;
    }
    return r != not;
}
fn feature(s: []const u8, m: Media) bool {
    if (std.mem.indexOfAny(u8, s, "<>=")) |_| {
        // width >= 600px, 400px <= width <= 700px
        var vals: [3]?f32 = .{ null, null, null };
        var ops: [2][2]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (n < 3) {
            const e = std.mem.indexOfAnyPos(u8, s, i, "<>=") orelse s.len;
            const t = trim(s[i..e]);
            vals[n] = measure(t, m) orelse length(t, m);
            n += 1;
            if (e >= s.len) break;
            const two = e + 1 < s.len and s[e + 1] == '=';
            if (n <= 2) ops[n - 1] = .{ s[e], if (two) '=' else 0 };
            i = e + 1 + @as(usize, @intFromBool(two));
        }
        for (0..n - 1) |k| {
            const x = vals[k] orelse return false;
            const y = vals[k + 1] orelse return false;
            const ok = switch (ops[k][0]) {
                '<' => if (ops[k][1] == '=') x <= y else x < y,
                '>' => if (ops[k][1] == '=') x >= y else x > y,
                else => x == y,
            };
            if (!ok) return false;
        }
        return true;
    }
    const at = std.mem.indexOfScalar(u8, s, ':') orelse {
        if (is(s, "prefers-reduced-motion")) return m.still;
        return is(s, "color") or is(s, "hover") or is(s, "pointer") or is(s, "any-hover") or measure(s, m) != null;
    };
    const name = trim(s[0..at]);
    const v = trim(s[at + 1 ..]);
    if (std.ascii.startsWithIgnoreCase(name, "min-")) return (measure(name[4..], m) orelse return false) >= (length(v, m) orelse return false);
    if (std.ascii.startsWithIgnoreCase(name, "max-")) return (measure(name[4..], m) orelse return false) <= (length(v, m) orelse return false);
    if (measure(name, m)) |x| return x == (length(v, m) orelse return false);
    if (is(name, "orientation")) return is(v, "portrait") == (m.h >= m.w);
    if (is(name, "prefers-color-scheme")) return is(v, if (m.dark) "dark" else "light");
    if (is(name, "prefers-reduced-motion")) return is(v, if (m.still) "reduce" else "no-preference");
    if (is(name, "hover") or is(name, "any-hover")) return is(v, "hover");
    if (is(name, "pointer") or is(name, "any-pointer")) return is(v, "fine");
    if (is(name, "display-mode")) return is(v, "browser");
    return is(v, "no-preference") or (is(v, "none") and !is(name, "scripting"));
}
fn measure(name: []const u8, m: Media) ?f32 {
    if (is(name, "width") or is(name, "device-width") or is(name, "inline-size")) return m.w;
    if (is(name, "height") or is(name, "device-height") or is(name, "block-size")) return m.h;
    if (is(name, "aspect-ratio")) return m.w / @max(1, m.h);
    if (is(name, "resolution") or is(name, "device-pixel-ratio") or is(name, "-webkit-device-pixel-ratio")) return m.dpr;
    return null;
}
/// The width that `sizes` of a picture names for this window.
pub fn widthIn(sizes: []const u8, m: Media) ?f32 {
    var i: usize = 0;
    while (i <= sizes.len) {
        const e = findAny(sizes, i, ",");
        const part = trim(sizes[i..e]);
        i = e + 1;
        // The last word is the width, what stands before it the condition.
        var from: usize = 0;
        while (true) {
            const k = findAny(part, from, " \t\r\n\x0c");
            if (k >= part.len) break;
            from = k + 1;
        }
        const w = length(part[from..], m) orelse continue;
        if (from == 0 or mediaCond(part[0..from], m, 0)) return w;
    }
    return null;
}
fn length(s: []const u8, m: Media) ?f32 {
    if (std.mem.indexOfScalar(u8, s, '(') != null) {
        const st = @import("style.sig");
        var mem: [4096]u8 align(4096) = undefined;
        var a = Arena{ .region = .{ .base = &mem, .size = mem.len, .committed = mem.len } };
        var c = st.Ctx{ .a = &a, .vw = m.w, .vh = m.h };
        return (st.length(s, &c) orelse return null).get(null);
    }
    const x = js.strings.decimalPrefix(s) orelse return null;
    const v: f32 = @floatCast(x.x);
    const u = trim(s[x.n..]);
    if (u.len == 0 or is(u, "px") or is(u, "x") or is(u, "dppx")) return v;
    if (is(u, "em") or is(u, "rem")) return v * 16;
    if (is(u, "vw")) return v * m.w / 100;
    if (is(u, "vh")) return v * m.h / 100;
    if (is(u, "dpi")) return v / 96;
    if (is(u, "cm")) return v * 37.795;
    if (u[0] == '/') return v / @as(f32, @floatCast((js.strings.decimalPrefix(trim(u[1..])) orelse return null).x));
    return null;
}
pub fn supports(s: []const u8) bool {
    return supported(s, 0);
}
fn supported(s0: []const u8, depth: u32) bool {
    if (depth == max_brackets) return false;
    const s = trim(s0);
    if (startsWord(s, "not")) return !supported(s[3..], depth + 1);
    var i: usize = 0;
    var r = true;
    var any = false;
    var first = true;
    while (i < s.len) {
        i = skip(s, i);
        if (i >= s.len) break;
        var v = false;
        if (s[i] == '(') {
            const e = closing(s, i);
            const in = trim(s[i + 1 .. e]);
            v = if (in.len > 0 and (in[0] == '(' or startsWord(in, "not"))) supported(in, depth + 1) else if (split(in)) |d| (if (toDecl(d)) |x| @import("style.sig").understood(x) else false) else false;
            i = @min(s.len, e + 1);
        } else {
            const w = word(s[i..]);
            if (w.len == 0) return false;
            i += w.len;
            if (is(w, "and")) continue;
            if (is(w, "or")) {
                any = true;
                continue;
            }
            if (i < s.len and s[i] == '(') {
                i = @min(s.len, closing(s, i) + 1);
                v = is(w, "selector");
            }
        }
        if (first) r = v else if (any) r = r or v else r = r and v;
        first = false;
    }
    return r;
}

// ── Text ────────────────────────────────────────────────────────────────────

pub const Raw = struct { name: []const u8, value: []const u8, important: bool };
/// The declarations of a style attribute or a block without rules.
pub const Decls = struct {
    s: []const u8,
    i: usize = 0,
    pub fn next(d: *Decls) ?Raw {
        while (d.i < d.s.len) {
            const e = findAny(d.s, d.i, ";}");
            const line = trim(d.s[d.i..e]);
            d.i = e + 1;
            if (split(line)) |r| return r;
        }
        return null;
    }
};
pub fn split(line: []const u8) ?Raw {
    const at = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const name = trim(line[0..at]);
    if (name.len == 0) return null;
    var v = trim(line[at + 1 ..]);
    var important = false;
    if (std.mem.lastIndexOfScalar(u8, v, '!')) |x| if (is(trim(v[x + 1 ..]), "important")) {
        important = true;
        v = trim(v[0..x]);
    };
    if (v.len == 0 and !std.mem.startsWith(u8, name, "--")) return null;
    return .{ .name = name, .value = v, .important = important };
}
pub fn toDecl(d: Raw) ?Decl {
    if (std.mem.startsWith(u8, d.name, "--")) return .{ .prop = .custom, .name = d.name, .value = d.value, .important = d.important };
    return .{ .prop = propOf(d.name) orelse return null, .value = d.value, .important = d.important };
}
/// Whether `a:hover {` or `--x: {`: only custom properties have braces.
fn looksLikeDecl(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "--");
}
pub fn isSpace(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}
fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c > 127;
}
pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
}
pub fn is(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
fn skip(s: []const u8, in0: usize) usize {
    var i = in0;
    while (i < s.len and isSpace(s[i])) i += 1;
    return i;
}
fn word(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (isWord(s[i]) or (i == 0 and s[i] == '@'))) i += 1;
    return s[0..i];
}
fn startsWord(s: []const u8, w: []const u8) bool {
    return is(word(s), w);
}
pub fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}
pub fn stringEnd(s: []const u8, in0: usize) usize {
    var i = in0 + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') i += 1 else if (s[i] == s[in0]) return i + 1;
    }
    return s.len;
}
/// Where the bracket at i closes; the end when it does not.
pub fn closing(s: []const u8, in0: usize) usize {
    var depth: usize = 0;
    var i = in0;
    while (i < s.len) {
        switch (s[i]) {
            '"', '\'' => {
                i = stringEnd(s, i);
                continue;
            },
            '\\' => i += 1,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
        i += 1;
    }
    return s.len;
}
/// Whether a value has more brackets in each other than anything reads.
pub fn tooNested(s: []const u8) bool {
    if (s.len <= 4 * max_brackets) return false;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        switch (s[i]) {
            '"', '\'' => {
                i = stringEnd(s, i);
                continue;
            },
            '\\' => i += 1,
            '(', '[', '{' => {
                depth += 1;
                if (depth > max_brackets) return true;
            },
            ')', ']', '}' => depth -|= 1,
            else => {},
        }
        i += 1;
    }
    return false;
}
/// The first of `chars` outside strings and brackets.
pub fn findAny(s: []const u8, in0: usize, chars: []const u8) usize {
    var i = in0;
    while (i < s.len) {
        const c = s[i];
        if (std.mem.indexOfScalar(u8, chars, c) != null) return i;
        switch (c) {
            '"', '\'' => {
                i = stringEnd(s, i);
                continue;
            },
            '\\' => i += 1,
            '(', '[' => {
                i = @min(s.len, closing(s, i) + 1);
                continue;
            },
            else => {},
        }
        i += 1;
    }
    return s.len;
}
/// A name, with its escapes undone.
fn ident(s: []const u8, i: *usize, b: []u8) ?[]const u8 {
    var n: usize = 0;
    while (i.* < s.len and n + 4 < b.len) {
        const c = s[i.*];
        if (isWord(c)) {
            b[n] = c;
            n += 1;
            i.* += 1;
        } else if (c == '\\' and i.* + 1 < s.len) {
            i.* += 1;
            var x: u32 = 0;
            var k: usize = 0;
            while (k < 6 and i.* < s.len and std.ascii.isHex(s[i.*])) : (k += 1) {
                x = x * 16 + (std.fmt.charToDigit(s[i.*], 16) catch unreachable);
                i.* += 1;
            }
            if (k > 0) {
                if (i.* < s.len and s[i.*] == ' ') i.* += 1;
                n += js.strings.encode(if (x > 0x10FFFF) 0xFFFD else x, b[n..]);
            } else {
                b[n] = s[i.*];
                n += 1;
                i.* += 1;
            }
        } else break;
    }
    return if (n == 0) null else b[0..n];
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
