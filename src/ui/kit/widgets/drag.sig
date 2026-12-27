//! Dragging: rows into another order, things onto other things, files from
//! the file manager.

const std = @import("std");
const canvas = @import("../canvas.sig");
const icons = @import("icons.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const alpha = canvas.withAlpha;

pub const Move = struct {
    from: usize,
    to: usize,

    /// Do it to a slice.
    pub fn apply(m: Move, comptime T: type, items: []T) void {
        if (m.from == m.to) return;
        const x = items[m.from];
        if (m.from < m.to) {
            std.mem.copyForwards(T, items[m.from..m.to], items[m.from + 1 .. m.to + 1]);
        } else std.mem.copyBackwards(T, items[m.to + 1 .. m.from + 1], items[m.to..m.from]);
        items[m.to] = x;
    }
};

const Lift = struct {
    on: bool = false,
    from: usize = 0,
    to: usize = 0,
    grab: f32 = 0,
    /// Moves with every drop, so that rows do not slide back afterwards.
    round: u32 = 0,
};

pub const Reorder = struct {
    ui: *Ui,
    st: *Lift,
    lift: Lift,
    rect: Rect,
    count: usize,
    row_h: f32,
    gap: f32,
    n: usize = 0,
    at: usize = 0,
    move: ?Move = null,

    pub const Row = struct { index: usize, rect: Rect, lifted: bool };

    /// The next row; the one being dragged comes last, above the others.
    pub fn next(r: *Reorder) ?Row {
        // (as it was when the frame began: a row is shown once)
        const st = r.lift;
        const pitch = r.row_h + r.gap;
        while (r.n < r.count) {
            const i = r.n;
            r.n += 1;
            if (st.on and i == st.from) continue;
            r.at = i;
            var shift: f32 = 0;
            if (st.on and i > st.from and i <= st.to) shift = -pitch;
            if (st.on and i < st.from and i >= st.to) shift = pitch;
            const y = r.rect.y + pitch * @as(f32, @floatFromInt(i)) + r.ui.ease(r.ui.id(r.ui.print("shift-{d}-{d}", .{ st.round, i })), "y", shift, 130);
            return .{ .index = i, .rect = Rect.init(r.rect.x, y, r.rect.w, r.row_h), .lifted = false };
        }
        if (r.n == r.count and st.on) {
            r.n += 1;
            r.at = st.from;
            const most = pitch * @as(f32, @floatFromInt(r.count - 1));
            const y = r.rect.y + std.math.clamp(r.ui.mouse.y - st.grab - r.rect.y, -6, most + 6);
            const box = Rect.init(r.rect.x, y, r.rect.w, r.row_h);
            r.ui.ok(r.ui.theme.sheet(r.ui.list, box, r.ui.theme.radius, canvas.withAlpha(r.ui.theme.popup, 0.97), 9));
            return .{ .index = st.from, .rect = box, .lifted = true };
        }
        return null;
    }

    /// The part of the current row to drag it by. With the keyboard: Alt+Up
    /// and Alt+Down while it has the focus.
    pub fn handle(r: *Reorder, rect: Rect, name: []const u8) void {
        const ui = r.ui;
        const st = r.st;
        const i = ui.interact(rect, ui.print("handle-{d}", .{r.at}), .{ .role = .button, .label = ui.print("Move {s}", .{name}), .value = ui.print("{d} of {d}", .{ r.at + 1, r.count }), .tip = "Drag, or Alt+Up and Alt+Down", .activate = false, .cursor = .move });
        const t = ui.theme;
        basic.icon(ui, rect, .grip, 0, if (i.hover or i.held) t.text else t.muted);
        if (i.ring) ui.ok(t.focusRing(ui.list, rect, 5));
        const pitch = r.row_h + r.gap;
        if (i.pressed) st.grab = ui.mouse.y - (r.rect.y + pitch * @as(f32, @floatFromInt(r.at)));
        if (i.held and !st.on and @abs(ui.mouse.y - ui.press_at.y) > 4) st.* = .{ .on = true, .from = r.at, .to = r.at, .grab = st.grab, .round = st.round };
        if (i.held and st.on) {
            const k = @round((ui.mouse.y - st.grab - r.rect.y) / pitch);
            st.to = @intFromFloat(std.math.clamp(k, 0, @as(f32, @floatFromInt(r.count - 1))));
            ui.again();
            if (ui.takeKey(.{}, .escape)) {
                ui.active = 0;
                st.to = st.from;
                r.drop();
            }
        } else if (st.on and st.from == r.at) {
            if (ui.cancelled == i.id) st.to = st.from;
            r.drop();
        }
        const up = ui.pressWith(i.id, .{ .alt = true }, .up);
        const down = ui.pressWith(i.id, .{ .alt = true }, .down);
        if ((up and r.at > 0) or (down and r.at + 1 < r.count)) {
            const to = if (up) r.at - 1 else r.at + 1;
            r.move = .{ .from = r.at, .to = to };
            ui.moveFocus(ui.id(ui.print("handle-{d}", .{to})));
        }
    }

    fn drop(r: *Reorder) void {
        const st = r.st;
        if (st.from != st.to) r.move = .{ .from = st.from, .to = st.to };
        st.* = .{ .round = st.round +% 1 };
        r.ui.again();
    }

    /// The move that was made this frame: apply it to your data.
    pub fn end(r: *Reorder) ?Move {
        r.ui.pop();
        return r.move;
    }

    pub fn height(r: *const Reorder) f32 {
        return @max(0, (r.row_h + r.gap) * @as(f32, @floatFromInt(r.count)) - r.gap);
    }
};

/// Rows the user can put in another order:
///     var r = ui.reorder(rect, "steps", n, 36, 4);
///     while (r.next()) |row| { r.handle(...); ... }
///     if (r.end()) |m| m.apply(Step, steps[0..n]);
pub fn reorder(ui: *Ui, rect: Rect, key: []const u8, count: usize, row_h: f32, gap: f32) Reorder {
    ui.push(key);
    const st = ui.keep(ui.id("lift"), "lift", Lift, .{});
    if (st.from >= count or st.to >= count) st.* = .{ .round = st.round };
    return .{ .ui = ui, .st = st, .lift = st.*, .rect = rect, .count = count, .row_h = row_h, .gap = gap };
}

/// Let widget `i` be dragged onto a dropTarget of the same `kind`; `label`
/// follows the pointer. A drag is not a click. True while it is dragged.
pub fn dragSource(ui: *Ui, i: ui_mod.Inter, kind: u32, payload: u64, label: []const u8) bool {
    if (ui.cargo) |*c| return c.source == i.id;
    if (!i.held or @abs(ui.mouse.x - ui.press_at.x) + @abs(ui.mouse.y - ui.press_at.y) < 6) return false;
    var c = Ui.Cargo{ .source = i.id, .kind = kind, .payload = payload, .label = undefined, .label_len = 0 };
    // (a long label is shortened with an ellipsis where it is drawn)
    var n = @min(label.len, c.label.len);
    while (n > 0 and n < label.len and label[n] & 0xC0 == 0x80) n -= 1;
    @memcpy(c.label[0..n], label[0..n]);
    c.label_len = @intCast(n);
    ui.cargo = c;
    ui.again();
    return true;
}

pub const Drop = struct {
    /// Something that fits is over it.
    over: bool = false,
    /// It was let go here.
    payload: ?u64 = null,
};

/// A place that takes what a dragSource of `kind` holds; lights up under it.
pub fn dropTarget(ui: *Ui, rect: Rect, kind: u32) Drop {
    const c = ui.cargo orelse return .{};
    if (c.kind != kind) return .{};
    const inside = ui.hot_layer <= ui.layer and rect.intersect(ui.list.clipRect()).contains(ui.mouse.x, ui.mouse.y);
    const t = ui.theme;
    ui.ok(ui.list.outline(rect, t.radius, if (inside) 2 else 1, if (inside) t.accent else alpha(t.accent, 0.4)));
    if (inside) ui.ok(ui.list.roundRect(rect, t.radius, t.chosen));
    if (!inside) return .{};
    const gone = ui.active != c.source and ui.cancelled != c.source;
    return .{ .over = true, .payload = if (gone) c.payload else null };
}

/// Called by Ui.end: the label at the pointer, and the end of the drag.
pub fn finish(ui: *Ui) void {
    const c = &ui.cargo.?;
    if (ui.takeKey(.{}, .escape)) ui.active = 0;
    if (ui.active != c.source) {
        ui.cargo = null;
        return ui.again();
    }
    if (!ui.beginTop()) return;
    defer ui.endOverlay();
    const t = ui.theme;
    const s = c.label[0..c.label_len];
    const w = @min(basic.textWidth(ui, s, .body) + 2 * t.pad, 280);
    const r = Rect.init(ui.mouse.x + 12, ui.mouse.y + 10, w, t.row);
    ui.ok(t.sheet(ui.list, r, t.radius, t.popup, 9));
    ui.ok(ui.sys.label(ui.list, layout.padded(r, t.pad, 0, t.pad, 0), s, t.style(.body), t.text, .start));
    ui.out.cursor = .move;
}

pub const ZoneResult = struct {
    /// Files dropped on it. The paths hold until the next `begin`'s events
    /// are asked for: copy what you keep.
    files: ?[]const []const u8 = null,
    /// It was clicked: open the file dialog.
    browse: bool = false,
};

/// A place for files.
pub fn dropZone(ui: *Ui, rect: Rect, key: []const u8, o: struct {
    title: []const u8 = "Drop files here",
    detail: []const u8 = "or click to choose",
    icon: icons.Icon = .upload,
    disabled: ?[]const u8 = null,
}) ZoneResult {
    const i = ui.interact(rect, key, .{ .role = .drop_zone, .label = o.title, .value = o.detail, .disabled = o.disabled });
    const t = ui.theme;
    if (i.visible) {
        ui.ok(ui.list.roundRect(rect, t.panel_radius, alpha(t.well, t.well[3] * 0.6)));
        if (i.hover and i.enabled) ui.ok(ui.list.roundRect(rect, t.panel_radius, t.hover));
        dashes(ui, rect.inset(1), if (!i.enabled) t.stroke else if (i.hover) t.accent else canvas.mix(t.stroke, t.accent, 0.5));
        const s = @round(t.options.font_size * 1.9);
        const a = t.leading(.strong);
        const b = t.leading(.small);
        const h = s + t.gap + a + b;
        var col = layout.column(layout.center(rect.inset(8), 1e6, h), .{});
        basic.icon(ui, col.next(s), o.icon, s, if (i.enabled) t.tone(.accent).ink else t.faint);
        col.skip(t.gap);
        ui.ok(ui.sys.label(ui.list, col.next(a), o.title, t.style(.strong), if (i.enabled) t.text else t.faint, .center));
        ui.ok(ui.sys.label(ui.list, col.next(b), o.detail, t.style(.small), if (i.enabled) t.muted else t.faint, .center));
        if (i.ring) ui.ok(t.focusRing(ui.list, rect, t.panel_radius));
    }
    var r = ZoneResult{ .browse = i.clicked };
    if (ui.dropped) |d| if (i.enabled and ui.hot_layer <= ui.layer and rect.intersect(ui.list.clipRect()).contains(d.x, d.y)) {
        r.files = d.files;
    };
    return r;
}

fn dashes(ui: *Ui, r: Rect, c: canvas.Color) void {
    const a: f32 = 12;
    const dash: f32 = 6;
    const l = ui.list;
    for (0..2) |k| {
        const y = if (k == 0) r.y else r.bottom();
        const x = if (k == 0) r.x else r.right();
        var at = r.x + a;
        while (at < r.right() - a) : (at += dash * 1.8) ui.ok(l.line(at, y, @min(at + dash, r.right() - a), y, 1.25, c));
        at = r.y + a;
        while (at < r.bottom() - a) : (at += dash * 1.8) ui.ok(l.line(x, at, x, @min(at + dash, r.bottom() - a), 1.25, c));
    }
    const q = std.math.pi / 2.0;
    ui.ok(l.arc(r.x + a, r.y + a, a, 2 * q, 3 * q, 1.25, c));
    ui.ok(l.arc(r.right() - a, r.y + a, a, 3 * q, 4 * q, 1.25, c));
    ui.ok(l.arc(r.right() - a, r.bottom() - a, a, 0, q, 1.25, c));
    ui.ok(l.arc(r.x + a, r.bottom() - a, a, q, 2 * q, 1.25, c));
}

test "a move puts one item elsewhere and keeps the order of the others" {
    var a = [_]u8{ 0, 1, 2, 3, 4 };
    (Move{ .from = 1, .to = 3 }).apply(u8, &a);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 3, 1, 4 }, &a);
    (Move{ .from = 3, .to = 0 }).apply(u8, &a);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 2, 3, 4 }, &a);
}
