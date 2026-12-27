//! Tables and trees, for any number of rows: only what shows is drawn.

const std = @import("std");
const canvas = @import("../canvas.sig");
const text_mod = @import("../text.sig");
const icons = @import("icons.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const scrolls = @import("scroll.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const alpha = canvas.withAlpha;

pub const MAX_COLUMNS = 24;

pub const Column = struct {
    title: []const u8,
    /// Its width, or (with `share`) its smallest width.
    width: f32 = 120,
    /// Of the space left over.
    share: f32 = 0,
    sort: bool = false,
    alignment: text_mod.Align = .start,
    tip: []const u8 = "",
};

/// Keep one in your state for each table.
pub const TableState = struct {
    scroll: scrolls.ScrollState = .{},
    /// The row with the keyboard.
    current: usize = 0,
    /// The column the rows are sorted by; sort them yourself when
    /// `TableResult.sorted` says it changed.
    sort: ?usize = null,
    descending: bool = false,
    /// Widths the user dragged; 0: the column's own.
    widths: [MAX_COLUMNS]f32 = @splat(0),
    anchor: usize = 0,
    grab: f32 = 0,
};

pub const TableOptions = struct {
    columns: []const Column,
    rows: usize,
    /// Null: the theme's.
    row_height: ?f32 = null,
    /// Which rows are selected, one bool each. Null: no selection beyond
    /// the current row.
    selected: ?[]bool = null,
    name: []const u8 = "Table",
};

pub const TableResult = struct {
    sorted: bool = false,
    selection_changed: bool = false,
    /// Enter or a double click on this row.
    activated: ?usize = null,
    /// The right button was clicked on this row.
    right_clicked: ?usize = null,
    /// The table's body, for ui.contextMenu.
    inter: ui_mod.Inter = .{},
};

pub const Table = struct {
    ui: *Ui,
    list: scrolls.List,
    st: *TableState,
    o: TableOptions,
    x: [MAX_COLUMNS]f32,
    w: [MAX_COLUMNS]f32,
    row: Rect = .{},
    result: TableResult,

    /// The next row that shows; put its cells into `cell(column)`.
    pub fn next(t: *Table) ?scrolls.Row {
        const ui = t.ui;
        const r = t.list.next() orelse return null;
        const th = ui.theme;
        t.row = r.rect;
        const on = if (t.o.selected) |s| s[r.index] else r.current;
        ui.describe(r.rect, ui.print("{d}", .{r.index}), .{ .role = .row, .selected = on });
        const face = r.rect.inset(1);
        if (on) ui.ok(ui.list.roundRect(face, 6, th.chosen)) else if (ui.over(r.rect)) ui.ok(ui.list.roundRect(face, 6, th.hover));
        if (r.current and t.list.inter.?.focused and ui.keyboard) ui.ok(ui.list.outline(face, 6, 1.5, th.focus));
        ui.ok(ui.list.rect(Rect.init(r.rect.x, r.rect.bottom() - 1, r.rect.w, 1), alpha(th.stroke, th.stroke[3] * 0.35)));
        return r;
    }

    /// Where column `c` of this row goes.
    pub fn cell(t: *const Table, c: usize) Rect {
        const pad = t.ui.theme.gap;
        return layout.padded(Rect.init(t.row.x + t.x[c], t.row.y, t.w[c], t.row.h), pad, 0, pad, 0);
    }

    /// `cell` with a text in it, aligned as the column says.
    pub fn text(t: *const Table, c: usize, s: []const u8, o_: basic.LabelOptions) void {
        var o = o_;
        if (o.alignment == .start) o.alignment = t.o.columns[c].alignment;
        basic.label(t.ui, t.cell(c), s, o);
    }

    pub fn end(t: *Table) TableResult {
        t.list.end();
        t.ui.pop();
        return t.result;
    }
};

/// Headers and rows:
///     var t = ui.table(rect, "models", &s.table, .{ .columns = &columns, .rows = n });
///     while (t.next()) |row| t.text(0, models[row.index].name, .{});
///     const r = t.end();
/// Click selects; Ctrl adds, Shift extends; Space and Ctrl+A too. Headers
/// sort on click and are dragged at their edge (or Ctrl+arrows) to resize.
pub fn table(ui: *Ui, rect: Rect, key: []const u8, st: *TableState, o: TableOptions) Table {
    const th = ui.theme;
    const n = @min(o.columns.len, MAX_COLUMNS);
    std.debug.assert(o.columns.len <= MAX_COLUMNS);
    ui.push(key);
    var out = Table{ .ui = ui, .list = undefined, .st = st, .o = o, .x = undefined, .w = undefined, .result = .{} };
    var parts: [MAX_COLUMNS]layout.Part = undefined;
    var least: f32 = 0;
    for (o.columns[0..n], 0..) |c, k| {
        const scale = th.options.font_size / 14;
        const w = if (st.widths[k] > 0) st.widths[k] else c.width * scale;
        parts[k] = if (st.widths[k] > 0 or c.share == 0) .{ .px = w } else .{ .share = c.share, .min = w };
        least += w;
    }
    const inner = rect.w - 10;
    const wide = @max(inner, least);
    var cells: [MAX_COLUMNS]Rect = undefined;
    layout.flex(Rect.init(0, 0, wide, 1), .x, 0, parts[0..n], &cells);
    for (0..n) |k| {
        out.x[k] = cells[k].x;
        out.w[k] = cells[k].w;
    }

    // The header moves from side to side with the rows.
    const head = Rect.init(rect.x, rect.y, rect.w, th.row);
    const sx: f32 = @floatCast(@round(st.scroll.x));
    ui.ok(ui.list.pushClip(head));
    ui.ok(ui.list.roundRectEx(head, .{ 7, 7, 0, 0 }, th.hover));
    for (o.columns[0..n], 0..) |c, k| {
        const r = Rect.init(head.x + out.x[k] - sx, head.y, out.w[k], head.h);
        const sorted = st.sort == k;
        const i = ui.interact(r, ui.print("head-{d}", .{k}), .{
            .role = .column_header,
            .label = c.title,
            .value = if (!sorted) "" else if (st.descending) "descending" else "ascending",
            .tip = c.tip,
            .focus = if (c.sort) .tab else .keep,
            .activate = c.sort,
            .cursor = if (c.sort) .hand else .arrow,
        });
        if (i.clicked and c.sort) {
            st.descending = sorted and !st.descending;
            st.sort = k;
            out.result.sorted = true;
            ui.again();
        }
        if (i.focused) {
            while (ui.pressWith(i.id, .{ .ctrl = true }, .right)) st.widths[k] = out.w[k] + 16;
            while (ui.pressWith(i.id, .{ .ctrl = true }, .left)) st.widths[k] = @max(40, out.w[k] - 16);
        }
        if (i.hover and c.sort) ui.ok(ui.list.rect(r, th.hover));
        var row = layout.row(layout.padded(r, th.gap, 0, th.gap, 0), .{ .gap = 3 });
        if (sorted) {
            const spot = row.last(basic.iconSize(ui) * 0.8);
            basic.icon(ui, spot, if (st.descending) .arrow_down else .arrow_up, spot.w, th.tone(.accent).ink);
        }
        ui.ok(ui.sys.label(ui.list, row.rest(), c.title, th.style(.tiny), if (sorted) th.text else th.muted, c.alignment));
        if (i.ring) ui.ok(ui.list.outline(r.inset(2), 5, 1.5, th.focus));
        const grip = Rect.init(r.right() - 5, r.y, 9, r.h);
        const g = ui.interact(grip, ui.print("grip-{d}", .{k}), .{ .role = .splitter, .label = ui.print("Width of {s}", .{c.title}), .focus = .keep, .activate = false, .cursor = .resize_h });
        if (g.pressed) st.grab = ui.mouse.x - out.w[k];
        if (g.pressed and g.clicks == 2) {
            st.widths[k] = 0;
        } else if (g.held and !g.pressed) st.widths[k] = @max(40, ui.mouse.x - st.grab);
        if (g.held) ui.again();
        ui.ok(ui.list.rect(Rect.init(r.right() - 1, r.y + 7, 1, r.h - 14), if (g.hover or g.held) th.accent else th.edge(th.accent, 0.2)));
    }
    ui.ok(ui.list.popClip());
    ui.ok(ui.list.rect(Rect.init(rect.x, head.bottom(), rect.w, 1), th.edge(th.accent, 0.4)));

    st.current = @min(st.current, o.rows -| 1);
    const was = st.current;
    const body = Rect.init(rect.x, head.bottom() + 1, rect.w, @max(0, rect.h - head.h - 1));
    out.list = scrolls.virtualList(ui, body, "body", .{ .count = o.rows, .row = o.row_height orelse th.row, .current = &st.current, .state = &st.scroll, .name = o.name, .content_w = if (wide > inner) wide else 0 });
    const i = out.list.inter.?;
    out.result.inter = i;
    out.result.activated = out.list.activated;
    if (i.right_clicked) out.result.right_clicked = under(&out.list);
    if (o.selected) |set| choose(ui, i, st, set, was, out.list.moved, &out.result);
    return out;
}

fn under(l: *const scrolls.List) ?usize {
    const y = l.ui.mouse.y - l.area.view.y + l.area.state.y;
    const k: usize = @intFromFloat(@max(0, @floor(y / l.o.row)));
    return if (k < l.count) k else null;
}

fn choose(ui: *Ui, i: ui_mod.Inter, st: *TableState, set: []bool, was: usize, moved: bool, r: *TableResult) void {
    if (set.len == 0) return;
    const cur = st.current;
    if (i.pressed) {
        if (ui.mods.ctrl) {
            set[cur] = !set[cur];
            st.anchor = cur;
        } else if (ui.mods.shift) {
            span(set, st.anchor, cur);
        } else {
            @memset(set, false);
            set[cur] = true;
            st.anchor = cur;
        }
        r.selection_changed = true;
    } else if (i.focused) {
        if (ui.press(i.id, .space)) {
            set[cur] = !set[cur];
            st.anchor = cur;
            r.selection_changed = true;
        }
        if (ui.pressWith(i.id, .{ .ctrl = true }, .a)) {
            @memset(set, true);
            r.selection_changed = true;
        }
        const down = ui.pressWith(i.id, .{ .shift = true }, .down);
        const up = ui.pressWith(i.id, .{ .shift = true }, .up);
        if (down or up) {
            st.current = if (down) @min(set.len - 1, cur + 1) else cur -| 1;
            span(set, st.anchor, st.current);
            r.selection_changed = true;
        } else if (moved and cur != was) {
            @memset(set, false);
            set[cur] = true;
            st.anchor = cur;
            r.selection_changed = true;
        }
    }
    if (r.selection_changed) ui.again();
}

fn span(set: []bool, a_: usize, b: usize) void {
    const a = @min(a_, set.len - 1);
    @memset(set, false);
    @memset(set[@min(a, b) .. @max(a, b) + 1], true);
}

// ── Trees ───────────────────────────────────────────────────────────────────

/// One node; a tree is a list of them, each followed by its children.
pub const Node = struct {
    label: []const u8,
    level: u8 = 0,
    /// Can be opened (also when its children are not loaded yet).
    parent: bool = false,
    icon: ?icons.Icon = null,
    detail: []const u8 = "",
};

pub const TreeResult = struct {
    /// Another node became the current one.
    moved: bool = false,
    /// Enter or a double click on a node without children.
    activated: ?usize = null,
    /// Opened or closed.
    toggled: ?usize = null,
    /// The right button was clicked on this node; `inter` for contextMenu.
    right_clicked: ?usize = null,
    inter: ui_mod.Inter = .{},
};

/// Nodes that open and close. `open[i]` belongs to node i; `current.*` is a
/// node. Right opens or goes in, Left closes or goes out.
pub fn tree(ui: *Ui, rect: Rect, key: []const u8, nodes: []const Node, open: []bool, current: *usize, o: struct { name: []const u8 = "Tree", state: ?*scrolls.ScrollState = null }) TreeResult {
    std.debug.assert(open.len == nodes.len);
    const t = ui.theme;
    var out = TreeResult{};
    // How many show, and which of them the current one is.
    var w = Walk{ .nodes = nodes, .open = open };
    var shown: usize = 0;
    var at: usize = 0;
    while (w.next()) |k| {
        if (k <= current.*) at = shown;
        shown += 1;
    }
    const before = at;
    var l = scrolls.virtualList(ui, rect, key, .{ .count = shown, .row = t.row, .current = &at, .name = o.name, .state = o.state });
    const i = l.inter.?;
    out.inter = i;
    if (shown == 0) {
        l.end();
        return out;
    }
    if (at != before) {
        current.* = nth(nodes, open, at);
        out.moved = true;
    }
    if (i.right_clicked) out.right_clicked = if (under(&l)) |n| nth(nodes, open, n) else null;
    const cur = @min(current.*, nodes.len - 1);
    if (i.focused) {
        if (ui.press(i.id, .right)) {
            if (nodes[cur].parent and !open[cur]) out.toggled = cur else if (cur + 1 < nodes.len and nodes[cur + 1].level > nodes[cur].level) {
                current.* = cur + 1;
                out.moved = true;
                l.show(at + 1);
            }
        }
        if (ui.press(i.id, .left)) {
            if (nodes[cur].parent and open[cur]) out.toggled = cur else {
                var k = cur;
                while (k > 0 and nodes[k].level >= nodes[cur].level) k -= 1;
                if (nodes[k].level < nodes[cur].level) {
                    current.* = k;
                    out.moved = true;
                    ui.again();
                }
            }
        }
        if (ui.press(i.id, .space) and nodes[cur].parent) out.toggled = cur;
    }
    if (l.activated != null) {
        if (nodes[cur].parent) out.toggled = cur else out.activated = cur;
    }
    const step = @round(t.options.font_size * 1.15);
    w = .{ .nodes = nodes, .open = open };
    var k = w.next();
    var n: usize = 0;
    while (l.next()) |row| {
        while (n < row.index) : (n += 1) k = w.next();
        const node = nodes[k.?];
        const on = k.? == current.*;
        ui.describe(row.rect, ui.print("{d}", .{k.?}), .{ .role = .tree_item, .label = node.label, .value = node.detail, .selected = on, .expanded = if (node.parent) open[k.?] else null });
        const face = Rect.init(row.rect.x, row.rect.y + 1, row.rect.w, row.rect.h - 2);
        if (on) basic.rowFace(ui, face, true, .{ .id = i.id }) else if (ui.over(row.rect)) ui.ok(ui.list.roundRect(face, 7, t.hover));
        if (on and i.ring) ui.ok(ui.list.outline(face, 7, 1.5, t.focus));
        for (0..node.level) |d| {
            const x = @round(face.x + 6 + step * (@as(f32, @floatFromInt(d)) + 0.5));
            ui.ok(ui.list.rect(Rect.init(x, row.rect.y, 1, row.rect.h), alpha(t.stroke, t.stroke[3] * 0.4)));
        }
        var line = layout.row(layout.padded(face, 6 + step * @as(f32, @floatFromInt(node.level)), 0, 8, 0), .{ .gap = 5 });
        const mark = line.next(step);
        if (node.parent) {
            basic.arrow(ui, mark, if (open[k.?]) 1 else 0, t.muted);
            if (i.pressed and i.clicks == 1 and Rect.init(mark.x - 4, row.rect.y, mark.w + 8, row.rect.h).contains(ui.mouse.x, ui.mouse.y)) out.toggled = k.?;
        }
        basic.rowText(ui, &line, node.label, node.icon, node.detail, true, on);
    }
    l.end();
    if (out.toggled) |x| {
        open[x] = !open[x];
        ui.again();
    }
    return out;
}

/// The nodes that show, from the first.
const Walk = struct {
    nodes: []const Node,
    open: []const bool,
    at: usize = 0,

    fn next(w: *Walk) ?usize {
        if (w.at >= w.nodes.len) return null;
        const k = w.at;
        w.at += 1;
        if (!w.open[k]) {
            while (w.at < w.nodes.len and w.nodes[w.at].level > w.nodes[k].level) w.at += 1;
        }
        return k;
    }
};

fn nth(nodes: []const Node, open: []const bool, n: usize) usize {
    var w = Walk{ .nodes = nodes, .open = open };
    var left = n;
    while (w.next()) |k| {
        if (left == 0) return k;
        left -= 1;
    }
    return 0;
}
