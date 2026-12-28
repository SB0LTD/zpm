//! Flowcharts: `flowchart TD` and `graph LR`, as the public Mermaid
//! documentation describes them.
const std = @import("std");
const rd = @import("reader.sig");
const gr = @import("graph.sig");
const sc = @import("scene.sig");
const Error = rd.Error;
const Reader = rd.Reader;
const NONE = gr.NONE;

pub fn direction(s: []const u8) ?gr.Dir {
    const map = .{ .{ "TB", .down }, .{ "TD", .down }, .{ "BT", .up }, .{ "LR", .right }, .{ "RL", .left }, .{ ">", .right }, .{ "<", .left }, .{ "^", .up }, .{ "v", .down } };
    inline for (map) |m| if (std.ascii.eqlIgnoreCase(s, m[0])) return m[1];
    return null;
}

pub const State = struct {
    classes: rd.Classes,
    /// The classes named for a node; they count when all are defined.
    uses: [512]struct { node: u32, name: []const u8 },
    n_uses: usize,
    link_all: gr.Style,
};

const Flow = struct {
    r: Reader,
    g: *gr.Graph,
    s: *State,
    group: u32 = NONE,
    depth: usize = 0,

    fn use(f: *Flow, node: u32, name: []const u8) Error!void {
        if (f.s.n_uses == f.s.uses.len) return error.TooLarge;
        f.s.uses[f.s.n_uses] = .{ .node = node, .name = name };
        f.s.n_uses += 1;
    }

    fn statement(f: *Flow) Error!void {
        const r = &f.r;
        const from = r.at;
        if (r.word("subgraph")) return f.subgraph(from);
        if (r.word("end")) {
            if (f.group == NONE) return r.badAt(from, "\"end\" without a subgraph");
            f.group = f.g.groups[f.group].parent;
            f.depth -= 1;
            return;
        }
        if (r.word("direction")) {
            const d = direction(r.line()) orelse return r.badAt(from, "the direction is not TB, BT, LR or RL");
            if (f.group == NONE) f.g.dir = d else f.g.groups[f.group].dir = d;
            return;
        }
        if (r.word("classDef")) return f.s.classes.define(trimEnd(r.line()));
        if (r.word("class")) {
            const l = trimEnd(r.line());
            const sp = std.mem.findLastAny(u8, l, " \t") orelse return r.badAt(from, "\"class\" needs nodes and a class name");
            var it = std.mem.tokenizeAny(u8, l[0..sp], ", \t");
            while (it.next()) |id| try f.use(try f.g.node(id, NONE), std.mem.trim(u8, l[sp..], " \t"));
            return;
        }
        if (r.word("style")) {
            const l = trimEnd(r.line());
            const sp = std.mem.findAny(u8, l, " \t") orelse return r.badAt(from, "\"style\" needs a node and a style");
            var it = std.mem.tokenizeScalar(u8, l[0..sp], ',');
            while (it.next()) |id| {
                const n = &f.g.nodes[try f.g.node(id, NONE)];
                n.style = rd.style(l[sp + 1 ..]).over(n.style);
            }
            return;
        }
        if (r.word("linkStyle")) {
            const l = trimEnd(r.line());
            const sp = std.mem.findAny(u8, l, " \t") orelse return r.badAt(from, "\"linkStyle\" needs numbers and a style");
            const st = rd.style(l[sp + 1 ..]);
            if (std.mem.eql(u8, l[0..sp], "default")) f.s.link_all = st else {
                var it = std.mem.tokenizeScalar(u8, l[0..sp], ',');
                while (it.next()) |x| {
                    const i = std.fmt.parseInt(usize, x, 10) catch return r.badAt(from, "\"linkStyle\" needs the numbers of lines");
                    if (i >= f.g.n_edges) return r.badAt(from, "\"linkStyle\" names a line that is not there");
                    f.g.edges[i].style = st.over(f.g.edges[i].style);
                }
            }
            return;
        }
        // Addresses and scripts of a diagram are never used.
        if (r.word("click") or r.word("accTitle")) return r.skipLine();
        if (r.word("accDescr")) {
            r.space();
            if (r.peek(0) != '{') return r.skipLine();
            r.at = (std.mem.findScalarPos(u8, r.src, r.at, '}') orelse return r.badAt(from, "the description is not closed")) + 1;
            return;
        }
        // `e1@{ animate: true }` says something about a line.
        var i = r.at;
        while (i < r.src.len and (std.ascii.isAlphanumeric(r.src[i]) or r.src[i] == '_')) i += 1;
        if (i > from and std.mem.startsWith(u8, r.src[i..], "@{")) {
            r.at = i + 2;
            const e = try f.closing(from);
            const s = r.src[r.at..e];
            r.at = e + 1;
            if (std.mem.find(u8, s, "shape") == null and std.mem.find(u8, s, "label") == null and f.g.find(r.src[from..i]) == null) return;
            r.at = from;
        }
        try f.chain();
    }

    fn subgraph(f: *Flow, from: usize) Error!void {
        const r = &f.r;
        if (f.depth == 16) return error.TooLarge;
        r.space();
        const at = r.at;
        var id: []const u8 = "";
        var title: []const u8 = "";
        const eol = std.mem.findAnyPos(u8, r.src, r.at, "\n;") orelse r.src.len;
        if (r.peek(0) != '"') while (r.at < eol and std.mem.findScalar(u8, " \t\r[", r.src[r.at]) == null) {
            r.at += 1;
        };
        id = r.src[at..r.at];
        r.space();
        if (r.peek(0) == '[') {
            r.at += 1;
            title = try f.until("]", from);
            r.at = std.mem.findAnyPos(u8, r.src, r.at, "\n;") orelse r.src.len;
        } else {
            // A title of several words is also the name.
            const l = trimEnd(r.src[at..eol]);
            r.at = eol;
            title = l;
            if (l.len > id.len) id = rd.unquote(l);
        }
        const parent = f.group;
        const g = try f.g.addGroup(.{ .title = try f.g.text(title, 13, 320), .parent = parent });
        const n = if (id.len == 0) try f.g.nameless(parent) else try f.g.node(id, NONE);
        if (f.g.nodes[n].is != NONE) return r.badAt(from, "two subgraphs have the same name");
        f.g.nodes[n].is = g;
        f.g.nodes[n].group = NONE;
        f.group = g;
        f.depth += 1;
    }

    /// The text up to `close`, which may be in quotes.
    fn until(f: *Flow, close: []const u8, from: usize) Error![]const u8 {
        const r = &f.r;
        const start = r.at;
        while (r.peek(0) == ' ' or r.peek(0) == '\t') r.at += 1;
        if (r.peek(0) == '"') {
            const e = std.mem.findScalarPos(u8, r.src, r.at + 1, '"') orelse return r.badAt(from, "a quote is not closed");
            const text = r.src[r.at .. e + 1];
            r.at = e + 1;
            while (r.peek(0) == ' ' or r.peek(0) == '\n') r.at += 1;
            if (r.take(close)) return text;
            r.at = start;
        }
        const e = std.mem.findPos(u8, r.src, r.at, close) orelse return r.badAt(from, "a bracket is not closed");
        const text = r.src[start..e];
        if (std.mem.findScalar(u8, text, '\n') != null) return r.badAt(from, "a bracket is not closed");
        r.at = e + close.len;
        return text;
    }

    /// `a & b --> c & d --> e`
    fn chain(f: *Flow) Error!void {
        const r = &f.r;
        var last: [64]u32 = undefined;
        var n = try f.several(&last);
        while (true) {
            r.space();
            var e = (try f.link()) orelse break;
            // A line may end after the arrow.
            r.space();
            if (r.peek(0) == '\n') r.blank();
            var next: [64]u32 = undefined;
            const m = try f.several(&next);
            for (last[0..n]) |a| for (next[0..m]) |b| {
                e.a = a;
                e.b = b;
                _ = try f.g.edge(e);
            };
            last = next;
            n = m;
        }
        r.space();
        if (!r.end() and r.peek(0) != '\n' and r.peek(0) != ';' and !r.starts("%%")) return r.bad("this is not a line, an arrow or a node");
    }

    fn several(f: *Flow, out: *[64]u32) Error!usize {
        const r = &f.r;
        var n: usize = 0;
        while (true) {
            r.space();
            if (n == out.len) return error.TooLarge;
            out[n] = try f.vertex();
            n += 1;
            const back = r.at;
            r.space();
            if (r.peek(0) != '&') {
                r.at = back;
                return n;
            }
            r.at += 1;
        }
    }

    fn vertex(f: *Flow) Error!u32 {
        const r = &f.r;
        const from = r.at;
        while (!r.end()) {
            const c = r.src[r.at];
            if (c <= ' ' or std.mem.findScalar(u8, "[](){}<>|;&\"@", c) != null) break;
            if (c == ':' and r.peek(1) == ':') break;
            if (r.at > from) {
                if (c == '-' and (r.peek(1) == '-' or r.peek(1) == '.')) break;
                if (c == '=' and r.peek(1) == '=') break;
                if (c == '~' and r.peek(1) == '~') break;
            } else if (c == '-' or c == '=') return r.bad("an arrow has nothing before it");
            r.at += 1;
        }
        const id = r.src[from..r.at];
        if (id.len == 0) return r.bad("a node's name was expected here");
        // `e1@-->` names a line; `e1@{ ... }` may speak of one.
        const known = f.g.find(id) != null;
        const i = try f.g.node(id, f.group);
        const node = &f.g.nodes[i];
        if (r.peek(0) == '@' and r.peek(1) == '{') {
            r.at += 2;
            const e = try f.closing(from);
            try f.attributes(node, r.src[r.at..e], from);
            r.at = e + 1;
        } else if (try f.bracket(from)) |b| {
            if (node.is == NONE) node.form = b.form;
            node.label = try f.g.text(b.text, 14, 210);
            node.named = true;
        } else if (!known and !node.named) node.label = try f.g.text(id, 14, 210);
        if (r.take(":::")) {
            const a = r.at;
            while (std.ascii.isAlphanumeric(r.peek(0)) or r.peek(0) == '_' or (r.peek(0) == '-' and r.peek(1) != '-')) r.at += 1;
            if (r.at == a) return r.bad("a class name was expected after \":::\"");
            try f.use(i, r.src[a..r.at]);
        }
        return i;
    }

    fn closing(f: *Flow, from: usize) Error!usize {
        var i = f.r.at;
        var quoted = false;
        while (i < f.r.src.len) : (i += 1) switch (f.r.src[i]) {
            '"' => quoted = !quoted,
            '}' => if (!quoted) return i,
            else => {},
        };
        return f.r.badAt(from, "a bracket is not closed");
    }

    const Bracket = struct { form: gr.Form, text: []const u8 };
    fn bracket(f: *Flow, from: usize) Error!?Bracket {
        const r = &f.r;
        const forms = .{
            .{ "(((", ")))", gr.Form.double_circle }, .{ "((", "))", gr.Form.circle }, .{ "([", "])", gr.Form.stadium },
            .{ "(", ")", gr.Form.round },             .{ "[[", "]]", gr.Form.subroutine }, .{ "[(", ")]", gr.Form.cylinder },
            .{ "{{", "}}", gr.Form.hexagon },         .{ "{", "}", gr.Form.diamond },      .{ ">", "]", gr.Form.flag },
        };
        if (r.take("[/") or r.take("[\\")) {
            const left = r.src[r.at - 1];
            const start = r.at;
            // It ends with "/]" or "\]", whichever comes first.
            const e = std.mem.findScalarPos(u8, r.src, start, ']') orelse return r.badAt(from, "a bracket is not closed");
            if (e == start or (r.src[e - 1] != '/' and r.src[e - 1] != '\\')) return r.badAt(from, "a slanted bracket is not closed");
            const right = r.src[e - 1];
            r.at = e + 1;
            const text = r.src[start .. e - 1];
            return .{ .text = text, .form = if (left == '/') (if (right == '/') .lean_right else .trapezoid) else if (right == '\\') .lean_left else .trapezoid_down };
        }
        inline for (forms) |x| if (r.take(x[0])) return .{ .form = x[2], .text = try f.until(x[1], from) };
        if (r.take("[")) return .{ .form = .box, .text = try f.until("]", from) };
        return null;
    }

    /// `shape: rounded, label: "text"`
    fn attributes(f: *Flow, n: *gr.Node, s: []const u8, from: usize) Error!void {
        var i: usize = 0;
        while (i < s.len) {
            var e = i;
            var quoted = false;
            while (e < s.len and (quoted or (s[e] != ',' and s[e] != '\n'))) : (e += 1) if (s[e] == '"') {
                quoted = !quoted;
            };
            const item = s[i..e];
            i = e + 1;
            const c = std.mem.findScalar(u8, item, ':') orelse continue;
            const key = std.mem.trim(u8, item[0..c], " \t\r\n");
            const value = rd.unquote(item[c + 1 ..]);
            if (std.mem.eql(u8, key, "shape")) {
                n.form = shapes.get(value) orelse return f.r.badAt(from, "this shape is not known");
                if (!n.named and (n.form == .dot or n.form == .ring or n.form == .crossed or n.form == .bar or n.form == .bolt or n.form == .hourglass)) n.label = .{};
            } else if (std.mem.eql(u8, key, "label")) {
                n.label = try f.g.text(value, 14, 210);
                n.named = true;
            }
        }
    }

    // ── Lines between nodes ─────────────────────────────────────────────────

    /// `-->`, `-- text -->`, `-.->|text|`, `<==>`, `~~~`, with a name before.
    fn link(f: *Flow) Error!?gr.Edge {
        const r = &f.r;
        const from = r.at;
        // A name: `e1@-->`
        {
            var i = r.at;
            while (i < r.src.len and (std.ascii.isAlphanumeric(r.src[i]) or r.src[i] == '_')) i += 1;
            if (i > r.at and i + 1 < r.src.len and r.src[i] == '@' and std.mem.findScalar(u8, "-=<xo~", r.src[i + 1]) != null) r.at = i + 1;
        }
        var e: gr.Edge = .{ .a = 0, .b = 0, .head_b = .none };
        const c = r.peek(0);
        if ((c == '<' or c == 'x' or c == 'o') and (std.mem.startsWith(u8, r.src[r.at + 1 ..], "--") or std.mem.startsWith(u8, r.src[r.at + 1 ..], "==") or std.mem.startsWith(u8, r.src[r.at + 1 ..], "-."))) {
            e.head_a = headOf(c);
            r.at += 1;
        }
        if (r.starts("~~~")) {
            const n = r.run('~');
            e.stroke = .hidden;
            e.len = short(n - 2);
            return e;
        }
        const body: enum { solid, thick, dotted } = if (r.starts("--")) .solid else if (r.starts("==")) .thick else if (r.starts("-.")) .dotted else {
            r.at = from;
            return null;
        };
        e.stroke = switch (body) { .solid => .solid, .thick => .thick, .dotted => .dotted };
        const start = r.at;
        if (try f.tail(&e, body == .dotted, if (body == .thick) '=' else '-')) {
            // Text in bars after it.
            const back = r.at;
            r.space();
            if (r.take("|")) {
                r.space();
                const quote = if (r.peek(0) == '"') std.mem.findScalarPos(u8, r.src, r.at + 1, '"') else null;
                const t = std.mem.findScalarPos(u8, r.src, quote orelse r.at, '|') orelse return r.badAt(from, "the text of an arrow is not closed");
                e.label = try f.g.text(r.src[r.at..t], 13, 200);
                r.at = t + 1;
            } else r.at = back;
            return e;
        }
        // The text stands between two halves: `-- text -->`.
        r.at = start + 2;
        const text_at = r.at;
        const eol = std.mem.findScalarPos(u8, r.src, r.at, '\n') orelse r.src.len;
        var i = r.at;
        var quoted = false;
        while (i + 1 < eol) : (i += 1) {
            if (r.src[i] == '"') quoted = !quoted;
            if (quoted) continue;
            const two = r.src[i..][0..2];
            const here = switch (body) {
                .solid => std.mem.eql(u8, two, "--"),
                .thick => std.mem.eql(u8, two, "=="),
                .dotted => std.mem.eql(u8, two, ".-") or std.mem.eql(u8, two, "-."),
            };
            if (!here) continue;
            r.at = i;
            if (try f.tail(&e, body == .dotted, if (body == .thick) '=' else '-')) {
                e.label = try f.g.text(r.src[text_at..i], 13, 200);
                return e;
            }
        }
        r.at = from;
        return r.badAt(from, "the arrow is not finished");
    }

    /// The end of a line: strokes and perhaps a head. False: it is only the
    /// first half of a line with text.
    fn tail(f: *Flow, e: *gr.Edge, dotted: bool, ch: u8) Error!bool {
        const r = &f.r;
        const from = r.at;
        var n: usize = 0;
        if (dotted) {
            _ = r.take("-");
            n = r.run('.');
            if (n == 0 or !r.take("-")) {
                r.at = from;
                return false;
            }
        } else n = r.run(ch);
        const c = r.peek(0);
        const next = r.peek(1);
        if (c == '>') {
            r.at += 1;
            e.head_b = .arrow;
        } else if ((c == 'x' or c == 'o') and (next == ' ' or next == '|' or next == '\t' or next == '\n' or next == '\r' or next == 0 or ((dotted or n >= 2) and e.head_a == headOf(c)))) {
            r.at += 1;
            e.head_b = headOf(c);
        } else if (dotted) {} else {
            if (n < 3) {
                r.at = from;
                return false;
            }
            n -= 1;
        }
        e.len = short(if (dotted) n else n - 1);
        return true;
    }
};

fn short(n: usize) u16 {
    return @intCast(std.math.clamp(n, 1, 8));
}
fn headOf(c: u8) gr.Head {
    return switch (c) { 'x' => .cross, 'o' => .circle, else => .arrow };
}
fn trimEnd(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r;");
}

/// The names of the general form `@{ shape: name }`.
const shapes = std.StaticStringMap(gr.Form).initComptime(.{
    .{ "rect", .box }, .{ "proc", .box }, .{ "process", .box }, .{ "rectangle", .box }, .{ "square", .box },
    .{ "rounded", .round }, .{ "event", .round }, .{ "round", .round },
    .{ "stadium", .stadium }, .{ "pill", .stadium }, .{ "terminal", .stadium },
    .{ "fr-rect", .subroutine }, .{ "framed-rectangle", .subroutine }, .{ "subproc", .subroutine }, .{ "subprocess", .subroutine }, .{ "subroutine", .subroutine },
    .{ "cyl", .cylinder }, .{ "cylinder", .cylinder }, .{ "database", .cylinder }, .{ "db", .cylinder },
    .{ "circle", .circle }, .{ "circ", .circle },
    .{ "odd", .flag },
    .{ "diam", .diamond }, .{ "decision", .diamond }, .{ "diamond", .diamond }, .{ "question", .diamond },
    .{ "hex", .hexagon }, .{ "hexagon", .hexagon }, .{ "prepare", .hexagon },
    .{ "lean-r", .lean_right }, .{ "in-out", .lean_right }, .{ "lean-right", .lean_right },
    .{ "lean-l", .lean_left }, .{ "out-in", .lean_left }, .{ "lean-left", .lean_left },
    .{ "trap-b", .trapezoid }, .{ "priority", .trapezoid }, .{ "trapezoid", .trapezoid }, .{ "trapezoid-bottom", .trapezoid },
    .{ "trap-t", .trapezoid_down }, .{ "inv-trapezoid", .trapezoid_down }, .{ "manual", .trapezoid_down }, .{ "trapezoid-top", .trapezoid_down },
    .{ "dbl-circ", .double_circle }, .{ "double-circle", .double_circle },
    .{ "text", .text },
    .{ "notch-rect", .card }, .{ "card", .card }, .{ "notched-rectangle", .card },
    .{ "lin-rect", .lined }, .{ "lin-proc", .lined }, .{ "lined-process", .lined }, .{ "lined-rectangle", .lined }, .{ "shaded-process", .lined },
    .{ "sm-circ", .dot }, .{ "small-circle", .dot }, .{ "start", .dot },
    .{ "f-circ", .dot }, .{ "filled-circle", .dot }, .{ "junction", .dot },
    .{ "fr-circ", .ring }, .{ "framed-circle", .ring }, .{ "stop", .ring },
    .{ "fork", .bar }, .{ "join", .bar },
    .{ "hourglass", .hourglass }, .{ "collate", .hourglass },
    .{ "brace", .brace_left }, .{ "brace-l", .brace_left }, .{ "comment", .brace_left }, .{ "brace-r", .brace_right }, .{ "braces", .braces },
    .{ "bolt", .bolt }, .{ "com-link", .bolt }, .{ "lightning-bolt", .bolt },
    .{ "doc", .document }, .{ "document", .document }, .{ "docs", .documents }, .{ "documents", .documents }, .{ "st-doc", .documents }, .{ "stacked-document", .documents },
    .{ "delay", .delay }, .{ "half-rounded-rectangle", .delay },
    .{ "h-cyl", .pipe }, .{ "das", .pipe }, .{ "horizontal-cylinder", .pipe },
    .{ "lin-cyl", .disk }, .{ "disk", .disk }, .{ "lined-cylinder", .disk },
    .{ "curv-trap", .display }, .{ "curved-trapezoid", .display }, .{ "display", .display },
    .{ "div-rect", .divided }, .{ "div-proc", .divided }, .{ "divided-process", .divided }, .{ "divided-rectangle", .divided },
    .{ "tri", .triangle }, .{ "extract", .triangle }, .{ "triangle", .triangle },
    .{ "flip-tri", .triangle_down }, .{ "flipped-triangle", .triangle_down }, .{ "manual-file", .triangle_down },
    .{ "win-pane", .window }, .{ "internal-storage", .window }, .{ "window-pane", .window },
    .{ "lin-doc", .lined_document }, .{ "lined-document", .lined_document }, .{ "tag-doc", .tagged_document }, .{ "tagged-document", .tagged_document },
    .{ "notch-pent", .pentagon }, .{ "loop-limit", .pentagon }, .{ "notched-pentagon", .pentagon },
    .{ "sl-rect", .slope }, .{ "manual-input", .slope }, .{ "sloped-rectangle", .slope },
    .{ "st-rect", .stack }, .{ "procs", .stack }, .{ "processes", .stack }, .{ "stacked-rectangle", .stack },
    .{ "flag", .tape }, .{ "paper-tape", .tape },
    .{ "bow-rect", .bow }, .{ "bow-tie-rectangle", .bow }, .{ "stored-data", .bow },
    .{ "cross-circ", .crossed }, .{ "crossed-circle", .crossed }, .{ "summary", .crossed },
    .{ "tag-rect", .tagged }, .{ "tag-proc", .tagged }, .{ "tagged-process", .tagged }, .{ "tagged-rectangle", .tagged },
    .{ "note", .note },
});

/// `r` stands after the word `flowchart` or `graph`.
pub fn read(r: Reader, g: *gr.Graph, s: *State) Error!void {
    s.classes.n = 0;
    s.n_uses = 0;
    s.link_all = .{};
    var f: Flow = .{ .r = r, .g = g, .s = s };
    f.r.space();
    if (std.ascii.startsWithIgnoreCase(f.r.rest(), "-elk")) f.r.at += 4;
    f.r.space();
    const from = f.r.at;
    while (!f.r.end() and f.r.src[f.r.at] > ' ' and f.r.src[f.r.at] != ';') f.r.at += 1;
    if (f.r.at > from) {
        const w = f.r.src[from..f.r.at];
        if (direction(w)) |d| g.dir = d else return f.r.badAt(from, "the direction is not TB, TD, BT, LR or RL");
    }
    while (true) {
        f.r.blank();
        if (f.r.end()) break;
        const at = f.r.at;
        try f.statement();
        if (f.r.at == at) return f.r.bad("this cannot be read");
    }
    if (f.group != NONE) return f.r.bad("a subgraph has no \"end\"");
    try finish(g, s);
}

/// Classes and styles, once all are known.
pub fn finish(g: *gr.Graph, s: *State) Error!void {
    // A style of its own counts most, then the classes, the last named first,
    // then the default.
    var own: [@import("layered.sig").max_nodes]gr.Style = undefined;
    for (g.nodes[0..g.n_nodes], own[0..g.n_nodes]) |*n, *o| o.* = n.style;
    var i = s.n_uses;
    while (i > 0) {
        i -= 1;
        const u = s.uses[i];
        if (s.classes.get(u.name)) |d| own[u.node] = own[u.node].over(d);
    }
    if (s.classes.get("default")) |d| for (g.nodes[0..g.n_nodes], own[0..g.n_nodes]) |*n, *o| if (n.is == NONE) {
        o.* = o.over(d);
    };
    for (g.nodes[0..g.n_nodes], own[0..g.n_nodes]) |*n, o| {
        n.style = o;
        if (n.is != NONE) g.groups[n.is].style = o;
    }
    for (g.edges[0..g.n_edges]) |*e| e.style = e.style.over(s.link_all);
}
