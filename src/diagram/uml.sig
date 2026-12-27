//! Class diagrams and state diagrams.
const std = @import("std");
const rd = @import("reader.sig");
const gr = @import("graph.sig");
const sc = @import("scene.sig");
const flow = @import("flow.sig");
const Error = rd.Error;
const Reader = rd.Reader;
const NONE = gr.NONE;

pub const Work = struct {
    flow: flow.State,
    /// The lines of each class, in the order they were read.
    members: [1600]struct { node: u32, text: []const u8, note: bool },
    /// Titles of classes: the name with `~T~`, and what stands in «».
    text: [32 * 1024]u8,
    n_text: usize,
};

fn copy(k: *Work, parts: []const []const u8) Error![]const u8 {
    const from = k.n_text;
    for (parts) |p| {
        if (k.n_text + p.len > k.text.len) return error.TooLarge;
        @memcpy(k.text[k.n_text..][0..p.len], p);
        k.n_text += p.len;
    }
    return k.text[from..k.n_text];
}
/// `List~int~` is written List<int>.
fn generic(k: *Work, s: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, s, '~') == null) return s;
    const from = k.n_text;
    var open = false;
    for (s, 0..) |c, i| {
        if (c != '~' or (i == 0 and s.len > 1 and std.mem.countScalar(u8, s, '~') % 2 == 1)) {
            _ = try copy(k, &.{s[i .. i + 1]});
            continue;
        }
        _ = try copy(k, &.{if (open) "&gt;" else "&lt;"});
        open = !open;
    }
    return k.text[from..k.n_text];
}

// ── Classes ─────────────────────────────────────────────────────────────────

const Class = struct {
    r: Reader,
    g: *gr.Graph,
    k: *Work,
    n: usize = 0,
    group: u32 = NONE,

    fn member(q: *Class, node: u32, text: []const u8) Error!void {
        const t = std.mem.trim(u8, text, " \t\r;");
        if (t.len == 0) return;
        if (q.n == q.k.members.len) return error.TooLarge;
        const note = std.mem.startsWith(u8, t, "<<") and std.mem.endsWith(u8, t, ">>");
        q.k.members[q.n] = .{ .node = node, .text = if (note) t[2 .. t.len - 2] else t, .note = note };
        q.n += 1;
    }
    /// A class by its name, which may be in back quotes and may have `~T~`.
    fn class(q: *Class, name0: []const u8, from: usize) Error!u32 {
        var name = std.mem.trim(u8, name0, " \t\r");
        var css: []const u8 = "";
        if (std.mem.find(u8, name, ":::")) |at| {
            css = std.mem.trim(u8, name[at + 3 ..], " ");
            name = std.mem.trim(u8, name[0..at], " ");
        }
        var label: ?[]const u8 = null;
        if (std.mem.findScalar(u8, name, '[')) |at| if (name[name.len - 1] == ']') {
            label = rd.unquote(name[at + 1 .. name.len - 1]);
            name = std.mem.trim(u8, name[0..at], " ");
        };
        if (name.len >= 2 and name[0] == '`' and name[name.len - 1] == '`') name = name[1 .. name.len - 1];
        if (name.len == 0) return q.r.badAt(from, "the name of a class is missing");
        if (std.mem.findAny(u8, name, " \t<>{}\"") != null) return q.r.badAt(from, "this line cannot be read");
        const base = name[0 .. std.mem.findScalar(u8, name, '~') orelse name.len];
        const i = try q.g.node(if (base.len > 0) base else name, q.group);
        const n = &q.g.nodes[i];
        n.form = .class;
        if (label != null or !n.named or base.len < name.len) {
            n.named = true;
            n.label = try q.g.text(label orelse try generic(q.k, name), 14, 260);
            n.label.bold = true;
        }
        if (css.len > 0) try q.use(i, css);
        return i;
    }
    fn use(q: *Class, node: u32, name: []const u8) Error!void {
        const s = &q.k.flow;
        if (s.n_uses == s.uses.len) return error.TooLarge;
        s.uses[s.n_uses] = .{ .node = node, .name = name };
        s.n_uses += 1;
    }

    fn body(q: *Class, node: u32, from: usize) Error!void {
        while (true) {
            const l = q.r.nextLine() orelse return q.r.badAt(from, "a class has no closing bracket");
            if (std.mem.eql(u8, l, "}")) return;
            if (std.mem.endsWith(u8, l, "}") and std.mem.findScalar(u8, l, '{') == null) {
                try q.member(node, l[0 .. l.len - 1]);
                return;
            }
            try q.member(node, l);
        }
    }

    /// `A "1" <|-- "many" B : text`
    fn relation(q: *Class, l: []const u8, from: usize) Error!bool {
        // The line itself is `--` or `..`, outside of quotes.
        var i: usize = 0;
        var quoted = false;
        const at = while (i + 1 < l.len) : (i += 1) {
            if (l[i] == '"' or l[i] == '`') quoted = !quoted;
            if (!quoted and ((l[i] == '-' and l[i + 1] == '-') or (l[i] == '.' and l[i + 1] == '.'))) break i;
            if (!quoted and l[i] == ':' and (i + 2 >= l.len or l[i + 1] != ':')) return false;
        } else return false;
        var a = l[0..at];
        var b = l[at + 2 ..];
        var e: gr.Edge = .{ .a = 0, .b = 0, .head_a = .none, .head_b = .none, .stroke = if (l[at] == '.') .dotted else .solid };
        const heads = .{ .{ "<|", "|>", gr.Head.triangle }, .{ "*", "*", gr.Head.diamond }, .{ "()", "()", gr.Head.circle }, .{ "o", "o", gr.Head.diamond_open }, .{ "<", ">", gr.Head.arrow } };
        inline for (heads) |h| {
            if (e.head_a == .none and std.mem.endsWith(u8, a, h[0]) and (h[0][0] != 'o' or a.len < 2 or a[a.len - 2] == ' ' or a[a.len - 2] == '"')) {
                e.head_a = h[2];
                a = a[0 .. a.len - h[0].len];
            }
            if (e.head_b == .none and std.mem.startsWith(u8, b, h[1]) and (h[1][0] != 'o' or b.len < 2 or b[1] == ' ' or b[1] == '"')) {
                e.head_b = h[2];
                b = b[h[1].len..];
            }
        }
        // The words after a colon that is not `:::`.
        var c: usize = 0;
        quoted = false;
        while (c < b.len) : (c += 1) {
            if (b[c] == '"' or b[c] == '`') quoted = !quoted;
            if (quoted or b[c] != ':') continue;
            if (std.mem.startsWith(u8, b[c..], ":::")) {
                c += 2;
                continue;
            }
            e.label = try q.g.text(b[c + 1 ..], 13, 200);
            b = b[0..c];
            break;
        }
        a = std.mem.trim(u8, a, " \t");
        b = std.mem.trim(u8, b, " \t");
        if (a.len > 1 and a[a.len - 1] == '"') if (std.mem.findScalarLast(u8, a[0 .. a.len - 1], '"')) |s| {
            e.end_a = try q.g.text(a[s..], 12, 120);
            a = a[0..s];
        };
        if (b.len > 1 and b[0] == '"') if (std.mem.findScalarPos(u8, b, 1, '"')) |s| {
            e.end_b = try q.g.text(b[0 .. s + 1], 12, 120);
            b = b[s + 1 ..];
        };
        e.a = try q.class(a, from);
        e.b = try q.class(b, from);
        _ = try q.g.edge(e);
        return true;
    }
};

pub fn classes(r: Reader, g: *gr.Graph, k: *Work) Error!void {
    k.flow.classes.n = 0;
    k.flow.n_uses = 0;
    k.flow.link_all = .{};
    k.n_text = 0;
    var q: Class = .{ .r = r, .g = g, .k = k };
    while (true) {
        q.r.blank();
        if (q.r.end()) break;
        const from = q.r.at;
        const l = q.r.line();
        if (std.mem.eql(u8, l, "}")) {
            if (q.group == NONE) return q.r.badAt(from, "a bracket is closed that was not opened");
            q.group = NONE;
        } else if (rd.after(l, "direction")) |x| {
            g.dir = flow.direction(x) orelse return q.r.badAt(from, "the direction is not TB, BT, LR or RL");
        } else if (rd.after(l, "namespace")) |x| {
            if (q.group != NONE or !std.mem.endsWith(u8, x, "{")) return q.r.badAt(from, "a namespace is written as: namespace Name {");
            q.group = try g.addGroup(.{ .title = try g.text(x[0 .. x.len - 1], 13, 320) });
        } else if (rd.after(l, "classDef")) |x| {
            try k.flow.classes.define(x);
        } else if (rd.after(l, "cssClass") orelse rd.after(l, "style")) |x| {
            const quoted = x.len > 0 and x[0] == '"';
            const e = if (quoted) std.mem.findScalarPos(u8, x, 1, '"') orelse return q.r.badAt(from, "a quote is not closed") else std.mem.findAny(u8, x, " \t") orelse return q.r.badAt(from, "a style is missing");
            var it = std.mem.tokenizeScalar(u8, x[if (quoted) 1 else 0..e], ',');
            const rest = std.mem.trim(u8, x[e + @intFromBool(quoted) ..], " \t;");
            while (it.next()) |name| {
                const i = try q.class(name, from);
                if (quoted) try q.use(i, rest) else g.nodes[i].style = rd.style(rest).over(g.nodes[i].style);
            }
        } else if (rd.after(l, "note")) |x| {
            const for_ = rd.after(x, "for");
            const a = std.mem.findScalar(u8, x, '"') orelse return q.r.badAt(from, "a note needs its text in quotes");
            const i = try g.nameless(q.group);
            g.nodes[i].form = .note;
            g.nodes[i].label = try g.text(x[a..], 13, 220);
            if (for_) |y| {
                const name = std.mem.trim(u8, y[0 .. std.mem.findScalar(u8, y, '"') orelse 0], " \t");
                _ = try g.edge(.{ .a = i, .b = try q.class(name, from), .stroke = .dotted, .head_b = .none });
            }
        } else if (rd.after(l, "click") != null or rd.after(l, "link") != null or rd.after(l, "callback") != null or rd.after(l, "accTitle") != null or rd.after(l, "accDescr") != null or rd.after(l, "title") != null) {
            // (nothing of it is used)
        } else if (std.mem.startsWith(u8, l, "<<")) {
            const e = std.mem.find(u8, l, ">>") orelse return q.r.badAt(from, "\"<<\" is not closed");
            try q.member(try q.class(l[e + 2 ..], from), l[0 .. e + 2]);
        } else if (rd.after(l, "class")) |x| {
            // `class A`, `class A["label"]`, `class A { ... }`, on one line too.
            const open = std.mem.findScalar(u8, x, '{');
            const i = try q.class(x[0 .. open orelse x.len], from);
            if (open) |o| {
                const inner = std.mem.trim(u8, x[o + 1 ..], " \t");
                if (std.mem.endsWith(u8, inner, "}")) try q.member(i, inner[0 .. inner.len - 1]) else {
                    if (inner.len > 0) try q.member(i, inner);
                    try q.body(i, from);
                }
            }
        } else if (try q.relation(l, from)) {} else if (std.mem.findScalar(u8, l, ':')) |c| {
            try q.member(try q.class(l[0..c], from), l[c + 1 ..]);
        } else return q.r.badAt(from, "this line cannot be read");
    }
    if (q.group != NONE) return q.r.bad("a namespace has no closing bracket");
    if (g.n_nodes == 0) return q.r.bad("the diagram has no classes");
    // The parts of each class, its lines together.
    for (g.nodes[0..g.n_nodes], 0..) |*n, i| {
        if (n.form != .class) continue;
        var title: []const u8 = "";
        for (k.members[0..q.n]) |m| if (m.node == i and m.note) {
            title = m.text;
        };
        if (title.len > 0) {
            // «interface» over the name.
            const first: u32 = @intCast(g.labels.n);
            const a = try g.text(try copy(k, &.{ "«", title, "»" }), 14, 260);
            for (0..n.label.count) |j| {
                if (g.labels.n == g.labels.lines.len) return error.TooLarge;
                g.labels.lines[g.labels.n] = g.labels.lines[n.label.first + j];
                g.labels.n += 1;
            }
            n.label.first = first;
            n.label.count += a.count;
            n.label.w = @max(n.label.w, a.w);
            n.label.h += a.h;
        }
        n.label.w *= 1.08;
        for (0..2) |which| {
            var out: sc.Label = .{ .first = @intCast(g.labels.n), .size = 13 };
            for (k.members[0..q.n]) |m| {
                if (m.node != i or m.note or (std.mem.findScalar(u8, m.text, '(') != null) != (which == 1)) continue;
                var t = m.text;
                // `$` static, `*` abstract: marks at the end.
                while (t.len > 0 and (t[t.len - 1] == '$' or t[t.len - 1] == '*')) t = t[0 .. t.len - 1];
                if (which == 1) if (std.mem.findScalarLast(u8, t, ')')) |c| if (c + 1 < t.len) {
                    const back = std.mem.trim(u8, t[c + 1 ..], " $*");
                    t = if (back.len == 0 or back[0] == ':') try copy(k, &.{ t[0 .. c + 1], " ", back }) else try copy(k, &.{ t[0 .. c + 1], " : ", back });
                };
                const part = try g.text(try generic(k, t), 13, 420);
                out.count += part.count;
                out.w = @max(out.w, part.w);
            }
            out.h = @as(f32, @floatFromInt(out.count)) * out.pitch();
            n.parts[which] = out;
        }
    }
    try flow.finish(g, &k.flow);
}

// ── States ──────────────────────────────────────────────────────────────────

const States = struct {
    r: Reader,
    g: *gr.Graph,
    k: *Work,
    group: u32 = NONE,
    /// For each open state: whether it was cut in parts by `--`.
    open: [16]struct { outer: u32, part: bool } = undefined,
    depth: usize = 0,

    /// `[*]` is the beginning on the left of an arrow and the end on its right.
    fn state(q: *States, name0: []const u8, target: bool, from: usize) Error!u32 {
        var name = std.mem.trim(u8, name0, " \t\r;");
        var css: []const u8 = "";
        if (std.mem.find(u8, name, ":::")) |at| {
            css = std.mem.trim(u8, name[at + 3 ..], " ");
            name = std.mem.trim(u8, name[0..at], " ");
        }
        if (name.len == 0) return q.r.badAt(from, "the name of a state is missing");
        if (std.mem.eql(u8, name, "[*]")) {
            var buf: [24]u8 = undefined;
            const id = std.fmt.bufPrint(&buf, "\x01{s}{d}", .{ if (target) "end" else "start", if (q.group == NONE) 9999 else q.group }) catch unreachable;
            const known = q.g.find(id);
            const i = known orelse try q.g.node(try copy(q.k, &.{id}), q.group);
            q.g.nodes[i].form = if (target) .ring else .dot;
            return i;
        }
        if (std.mem.findAny(u8, name, " \t<>{}\"") != null) return q.r.badAt(from, "this line cannot be read");
        const known = q.g.find(name) != null;
        const i = try q.g.node(name, q.group);
        if (!known) {
            q.g.nodes[i].form = .round;
            q.g.nodes[i].label = try q.g.text(name, 14, 210);
        }
        if (css.len > 0) try q.use(i, css);
        return i;
    }
    fn use(q: *States, node: u32, name: []const u8) Error!void {
        const s = &q.k.flow;
        if (s.n_uses == s.uses.len) return error.TooLarge;
        s.uses[s.n_uses] = .{ .node = node, .name = name };
        s.n_uses += 1;
    }

    fn describe(q: *States, i: u32, text: []const u8) Error!void {
        const n = &q.g.nodes[i];
        if (n.is != NONE) {
            q.g.groups[n.is].title = try q.g.text(text, 13, 320);
        } else if (n.named) {
            // Another line under the first.
            const a = try q.g.text(text, 14, 240);
            const first: u32 = @intCast(q.g.labels.n);
            for ([_]sc.Label{ n.label, a }) |l| for (0..l.count) |j| {
                if (q.g.labels.n == q.g.labels.lines.len) return error.TooLarge;
                q.g.labels.lines[q.g.labels.n] = q.g.labels.lines[l.first + j];
                q.g.labels.n += 1;
            };
            n.label = .{ .first = first, .count = n.label.count + a.count, .w = @max(n.label.w, a.w), .h = n.label.h + a.h };
        } else {
            n.label = try q.g.text(text, 14, 240);
            n.named = true;
        }
    }

    fn enter(q: *States, i: u32, from: usize) Error!void {
        if (q.depth == q.open.len) return error.TooLarge;
        const n = &q.g.nodes[i];
        if (n.is != NONE) return q.r.badAt(from, "this state is opened twice");
        const g = try q.g.addGroup(.{ .title = if (n.label.count > 0) .{ .first = n.label.first, .count = n.label.count, .w = n.label.w, .h = n.label.h } else .{}, .parent = q.group });
        n.is = g;
        n.group = NONE;
        q.open[q.depth] = .{ .outer = q.group, .part = false };
        q.depth += 1;
        q.group = g;
    }
};

pub fn states(r: Reader, g: *gr.Graph, k: *Work) Error!void {
    k.flow.classes.n = 0;
    k.flow.n_uses = 0;
    k.flow.link_all = .{};
    k.n_text = 0;
    var q: States = .{ .r = r, .g = g, .k = k };
    while (true) {
        q.r.blank();
        if (q.r.end()) break;
        const from = q.r.at;
        const l = q.r.line();
        if (std.mem.eql(u8, l, "}")) {
            if (q.depth == 0) return q.r.badAt(from, "a bracket is closed that was not opened");
            q.depth -= 1;
            q.group = q.open[q.depth].outer;
        } else if (std.mem.eql(u8, l, "--")) {
            if (q.depth == 0) return q.r.badAt(from, "\"--\" stands only inside a state");
            const o = &q.open[q.depth - 1];
            if (!o.part) {
                // What was read so far becomes the first part.
                const whole = q.group;
                const first = try g.addGroup(.{ .parent = whole, .dashed = true });
                for (g.nodes[0..g.n_nodes]) |*n| if (n.group == whole) {
                    n.group = first;
                };
                for (g.groups[0..first]) |*x| if (x.parent == whole) return q.r.badAt(from, "parts beside a state with states of its own are not drawn yet");
                o.part = true;
                q.group = try g.addGroup(.{ .parent = whole, .dashed = true });
            } else q.group = try g.addGroup(.{ .parent = g.groups[q.group].parent, .dashed = true });
        } else if (rd.after(l, "direction")) |x| {
            const d = flow.direction(x) orelse return q.r.badAt(from, "the direction is not TB, BT, LR or RL");
            if (q.group == NONE) g.dir = d else g.groups[q.group].dir = d;
        } else if (rd.after(l, "classDef")) |x| {
            try k.flow.classes.define(x);
        } else if (rd.after(l, "class")) |x| {
            const sp = std.mem.findLastAny(u8, x, " \t") orelse return q.r.badAt(from, "\"class\" needs states and a class name");
            var it = std.mem.tokenizeAny(u8, x[0..sp], ", \t");
            while (it.next()) |id| try q.use(try q.state(id, false, from), std.mem.trim(u8, x[sp..], " \t;"));
        } else if (rd.after(l, "style")) |x| {
            const sp = std.mem.findAny(u8, x, " \t") orelse return q.r.badAt(from, "a style is missing");
            const n = &g.nodes[try q.state(x[0..sp], false, from)];
            n.style = rd.style(x[sp..]).over(n.style);
        } else if (rd.after(l, "note")) |x| {
            const y = rd.after(x, "left of") orelse rd.after(x, "right of") orelse return q.r.badAt(from, "a note stands \"left of\" or \"right of\" a state");
            const c = std.mem.findScalar(u8, y, ':');
            const of = try q.state(y[0 .. c orelse y.len], false, from);
            var text: []const u8 = "";
            if (c) |at| text = y[at + 1 ..] else {
                if (q.r.at < q.r.src.len) q.r.at += 1;
                const start = q.r.at;
                var stop = start;
                while (true) {
                    stop = q.r.at;
                    const line = q.r.nextLine() orelse return q.r.badAt(from, "the note has no \"end note\"");
                    if (std.mem.eql(u8, line, "end note")) break;
                }
                text = std.mem.trim(u8, q.r.src[start..stop], " \t\r\n");
            }
            const i = try g.nameless(if (g.nodes[of].is != NONE) g.groups[g.nodes[of].is].parent else g.nodes[of].group);
            g.nodes[i].form = .note;
            g.nodes[i].label = try g.text(text, 13, 220);
            _ = try g.edge(.{ .a = of, .b = i, .stroke = .dotted, .head_b = .none });
        } else if (rd.after(l, "state")) |x0| {
            const open = std.mem.endsWith(u8, x0, "{");
            const x = std.mem.trim(u8, if (open) x0[0 .. x0.len - 1] else x0, " \t");
            if (x.len > 0 and x[0] == '"') {
                const e = std.mem.findScalarPos(u8, x, 1, '"') orelse return q.r.badAt(from, "a quote is not closed");
                const id = rd.after(std.mem.trim(u8, x[e + 1 ..], " \t"), "as");
                const i = try q.state(id orelse x[1..e], false, from);
                g.nodes[i].label = try g.text(x[1..e], 14, 240);
                g.nodes[i].named = true;
                if (open) try q.enter(i, from);
            } else {
                const mark = std.mem.find(u8, x, "<<") orelse std.mem.find(u8, x, "[[");
                const i = try q.state(x[0 .. mark orelse x.len], false, from);
                if (mark) |at| {
                    const w = x[at + 2 .. @max(at + 2, x.len -| 2)];
                    const n = &g.nodes[i];
                    n.label = .{};
                    n.form = if (std.mem.eql(u8, w, "choice")) .diamond else if (std.mem.eql(u8, w, "fork") or std.mem.eql(u8, w, "join")) .bar else return q.r.badAt(from, "this kind of state is not known");
                }
                if (open) try q.enter(i, from);
            }
        } else if (std.mem.eql(u8, l, "hide empty description") or rd.after(l, "accTitle") != null or rd.after(l, "accDescr") != null or rd.after(l, "title") != null or rd.after(l, "scale") != null or rd.after(l, "click") != null) {
            // (nothing of it is used)
        } else if (std.mem.find(u8, l, "-->")) |at| {
            var to = l[at + 3 ..];
            var e: gr.Edge = .{ .a = try q.state(l[0..at], false, from), .b = 0 };
            var c: usize = 0;
            while (c < to.len) : (c += 1) if (to[c] == ':') {
                if (std.mem.startsWith(u8, to[c..], ":::")) {
                    c += 2;
                    continue;
                }
                e.label = try g.text(to[c + 1 ..], 13, 200);
                to = to[0..c];
                break;
            };
            e.b = try q.state(to, true, from);
            _ = try g.edge(e);
        } else {
            var c: usize = 0;
            const colon: ?usize = while (c < l.len) : (c += 1) {
                if (l[c] != ':') continue;
                if (std.mem.startsWith(u8, l[c..], ":::")) c += 2 else break c;
            } else null;
            const i = try q.state(l[0 .. colon orelse l.len], false, from);
            if (colon) |at| try q.describe(i, l[at + 1 ..]);
        }
    }
    if (q.depth > 0) return q.r.bad("a state has no closing bracket");
    if (g.n_nodes == 0) return q.r.bad("the diagram has no states");
    try flow.finish(g, &k.flow);
}
