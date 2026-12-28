//! Text, buttons and the other small widgets. Called as methods of `Ui`;
//! docs/ui/WIDGETS.md in sbai shows each with an example.

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const input = @import("../input.sig");
const icons = @import("icons.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const themes = @import("theme.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const Color = canvas.Color;
const Icon = icons.Icon;
const Tone = themes.Tone;
const TextStyle = themes.TextStyle;
const alpha = canvas.withAlpha;

/// One entry of a radio group, segmented control, tab bar, select or
/// combobox.
pub const Choice = struct {
    label: []const u8,
    /// A second, quieter text (selects and comboboxes).
    detail: []const u8 = "",
    icon: ?Icon = null,
    disabled: ?[]const u8 = null,
};

// ── Text ────────────────────────────────────────────────────────────────────

pub const LabelOptions = struct {
    style: TextStyle = .body,
    muted: bool = false,
    tone: ?Tone = null,
    color: ?Color = null,
    /// `start`: left, or right for right-to-left text.
    alignment: text.Align = .start,
};

fn colorOf(ui: *Ui, o: LabelOptions) Color {
    if (o.color) |c| return c;
    if (o.tone) |t| return ui.theme.tone(t).ink;
    return if (o.muted) ui.theme.muted else ui.theme.text;
}

/// One line, centred from top to bottom of `rect`; cut with an ellipsis when
/// too wide, and then the whole of it shows on hover.
pub fn label(ui: *Ui, rect: Rect, str: []const u8, o: LabelOptions) void {
    ui.describe(rect, "", .{ .role = if (o.style == .heading or o.style == .title or o.style == .display) .heading else .text, .label = str });
    if (!ui.list.visible(rect)) return;
    const style = ui.theme.style(o.style);
    ui.ok(ui.sys.label(ui.list, rect, str, style, colorOf(ui, o), o.alignment));
    if (ui.over(rect) and ui.sys.fit(str, style, rect.w).cut) cutTip(ui, rect, str);
}

fn cutTip(ui: *Ui, rect: Rect, str: []const u8) void {
    ui.wantTip(.{
        .id = std.hash.Wyhash.hash(@as(u32, @bitCast(rect.x)) ^ (@as(u64, @as(u32, @bitCast(rect.y))) << 32), str) | 1,
        .hover = true,
    }, rect, str);
}

/// Wrapped text from the top of `rect`; returns its height. Lines below the
/// rectangle are not cut off: measure with textHeight first.
pub fn paragraph(ui: *Ui, rect: Rect, str: []const u8, o: LabelOptions) f32 {
    ui.describe(rect, "", .{ .role = .text, .label = str });
    const style = ui.theme.style(o.style);
    const lead = ui.theme.leading(o.style);
    const cap = ui.sys.metrics(style).cap_height;
    const clip = ui.list.clipRect();
    const color = colorOf(ui, o);
    var it = ui.sys.wrapper(str, style, rect.w);
    var y = rect.y;
    while (it.next() catch |e| blk: {
        ui.fail(e);
        break :blk null;
    }) |line| : (y += lead) {
        if (y + lead * 1.5 < clip.y or y - lead * 0.5 > clip.bottom()) continue;
        const x = ui.sys.lineX(str, line, style, rect.x, rect.w, o.alignment) catch rect.x;
        ui.ok(ui.sys.drawLine(ui.list, x, y + (lead + cap) / 2, str, line.range(), style, color));
    }
    return y - rect.y;
}

pub fn textWidth(ui: *Ui, str: []const u8, style: TextStyle) f32 {
    return @ceil(ui.sys.measure(str, ui.theme.style(style)));
}

pub fn textHeight(ui: *Ui, str: []const u8, style: TextStyle, width: f32) f32 {
    var it = ui.sys.wrapper(str, ui.theme.style(style), width);
    var n: f32 = 0;
    while (it.next() catch null) |_| n += 1;
    return n * ui.theme.leading(style);
}

/// An icon in the middle of `rect`, `size` across (0: as large as text).
pub fn icon(ui: *Ui, rect: Rect, which: Icon, size: f32, color: Color) void {
    const s = @round(if (size > 0) size else iconSize(ui));
    ui.ok(icons.draw(ui.list, which, @round(rect.x + (rect.w - s) / 2), @round(rect.y + (rect.h - s) / 2), s, color));
}

pub fn iconSize(ui: *const Ui) f32 {
    return @round(ui.theme.options.font_size * 1.22);
}

// ── Surfaces ────────────────────────────────────────────────────────────────

pub const PanelOptions = struct {
    raised: bool = false,
    elevation: f32 = 6,
    radius: ?f32 = null,
};

/// A sheet of glass to put things on.
pub fn panel(ui: *Ui, rect: Rect, o: PanelOptions) void {
    ui.ok(ui.theme.sheet(ui.list, rect, o.radius orelse ui.theme.panel_radius, if (o.raised) ui.theme.raised else ui.theme.surface, o.elevation));
}

/// A line across the middle of `rect`, fading out at both ends.
pub fn divider(ui: *Ui, rect: Rect) void {
    ui.ok(ui.theme.divider(ui.list, rect.x, @round(rect.y + rect.h / 2), rect.w));
}

fn wash(ui: *Ui, rect: Rect, radius: f32, i: ui_mod.Inter) void {
    const c = if (i.held and i.hover) ui.theme.press else ui.theme.hover;
    const k = ui.ease(i.id, "hover", if (i.enabled and (i.hover or i.held)) 1 else 0, 110);
    if (k > 0) ui.ok(ui.list.roundRect(rect, radius, alpha(c, c[3] * k)));
}

fn focusRing(ui: *Ui, rect: Rect, radius: f32, i: ui_mod.Inter) void {
    if (i.ring) ui.ok(ui.theme.focusRing(ui.list, rect, radius));
}

// ── Buttons ─────────────────────────────────────────────────────────────────

pub const ButtonOptions = struct {
    kind: Kind = .normal,
    icon: ?Icon = null,
    icon_end: ?Icon = null,
    /// Why it cannot be pressed (null: it can).
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
    /// Shown in the tooltip; the application acts on it with ui.shortcut.
    shortcut: ?input.Shortcut = null,
    /// Pressed in: a tool that is on.
    selected: bool = false,
    /// A click leaves the keyboard where it is (the buttons of an editor).
    keep_focus: bool = false,
    expanded: ?bool = null,
    /// The label at the start instead of the middle.
    start: bool = false,

    pub const Kind = enum {
        normal,
        /// The one thing to do here.
        primary,
        /// No box until hovered.
        quiet,
        danger,
    };
};

/// True when clicked or activated by Enter or Space.
pub fn button(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, o: ButtonOptions) bool {
    return press(ui, rect, key, str, o, false).clicked;
}

/// How wide a button with this label wants to be.
pub fn buttonWidth(ui: *Ui, str: []const u8, with_icon: bool) f32 {
    return textWidth(ui, str, .strong) + 2 * ui.theme.pad + (if (with_icon) iconSize(ui) + ui.theme.gap else 0);
}

/// A square button with only an icon; `name` is its label and its tooltip.
pub fn iconButton(ui: *Ui, rect: Rect, key: []const u8, which: Icon, name: []const u8, o_: ButtonOptions) bool {
    var o = o_;
    o.icon = which;
    if (o.kind == .normal) o.kind = .quiet;
    if (o.tip.len == 0) o.tip = name;
    return press(ui, rect, key, name, o, true).clicked;
}

/// The button behind button, iconButton and the menu buttons.
pub fn press(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, o: ButtonOptions, bare: bool) ui_mod.Inter {
    var tip = o.tip;
    if (o.shortcut) |s| {
        var buf: [40]u8 = undefined;
        const name = s.text(&buf) catch "";
        tip = if (tip.len > 0) ui.print("{s}  {s}", .{ tip, name }) else ui.string(name);
    }
    const i = ui.interact(rect, key, .{
        .role = .button,
        .label = str,
        .disabled = o.disabled,
        .tip = tip,
        .focus = if (o.keep_focus) .stop else .tab,
        .selected = o.selected,
        .expanded = o.expanded,
    });
    if (!i.visible) return i;
    const t = ui.theme;
    const radius = @min(t.radius, rect.h / 2);
    var ink = t.text;
    switch (o.kind) {
        .primary, .danger => {
            ui.ok(t.button(ui.list, rect, radius, if (o.kind == .primary) t.fill else t.danger_fill, i.look()));
            ink = t.on_fill;
        },
        .normal => {
            ui.ok(ui.list.roundRect(rect, radius, if (i.enabled) t.raised else alpha(t.raised, t.raised[3] * 0.5)));
            wash(ui, rect, radius, i);
            ui.ok(ui.list.outline(rect, radius, 1, if (i.hover and i.enabled) t.edge(t.accent, 0.75) else t.edge(t.accent, 0.25)));
        },
        .quiet => {
            wash(ui, rect, radius, i);
            if (t.options.mode == .contrast and i.hover) ui.ok(ui.list.outline(rect, radius, 1, t.stroke));
            ink = if (i.hover or !bare) t.text else t.muted;
        },
    }
    if (o.selected) {
        ui.ok(ui.list.roundRect(rect, radius, t.chosen));
        ink = if (o.kind == .quiet or o.kind == .normal) t.tone(.accent).ink else ink;
    }
    if (!i.enabled) ink = t.faint;
    content(ui, rect, str, o, ink, bare);
    focusRing(ui, rect, radius, i);
    return i;
}

fn content(ui: *Ui, rect: Rect, str: []const u8, o: ButtonOptions, ink: Color, bare: bool) void {
    const size = iconSize(ui);
    if (bare) {
        if (o.icon) |which| icon(ui, rect, which, @min(size, @min(rect.w, rect.h)), ink);
        return;
    }
    const t = ui.theme;
    const pad = @min(t.pad, rect.w * 0.12);
    var row = layout.row(layout.padded(rect, pad, 0, pad, 0), .{ .gap = @round(t.gap * 0.8) });
    const style = t.style(.strong);
    if (!o.start) {
        const n = @as(f32, @floatFromInt(@as(u8, @intFromBool(o.icon != null)) + @intFromBool(o.icon_end != null)));
        const all = @ceil(ui.sys.measure(str, style)) + n * (size + row.gap);
        if (all < row.area.w) row = .{ .axis = .x, .gap = row.gap, .area = layout.center(row.area, all, rect.h) };
    }
    if (o.icon) |which| icon(ui, row.next(size), which, size, ink);
    if (o.icon_end) |which| icon(ui, row.last(size), which, size, ink);
    ui.ok(ui.sys.label(ui.list, row.rest(), str, style, ink, .start));
    if (ui.over(rect) and o.tip.len == 0 and o.disabled == null and ui.sys.fit(str, style, row.rest().w).cut) cutTip(ui, rect, str);
}

pub const SplitResult = enum { none, main, more };

/// A button with a second part for its other choices: open a menu on `.more`
/// (ui.menuButton's items through ui.menu with `anchor`).
pub fn splitButton(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, o: ButtonOptions) SplitResult {
    ui.push(key);
    defer ui.pop();
    const w = @round(rect.h * 0.9);
    var r = SplitResult.none;
    const a = Rect.init(rect.x, rect.y, rect.w - w - 1, rect.h);
    if (press(ui, a, "main", str, o, false).clicked) r = .main;
    var m = o;
    m.icon = .chevron_down;
    m.tip = "More choices";
    m.shortcut = null;
    if (press(ui, Rect.init(a.right() + 1, rect.y, w, rect.h), "more", "More choices", m, true).clicked) r = .more;
    return r;
}

/// Text that acts; true when clicked. The application opens the address.
pub fn link(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, o: struct { disabled: ?[]const u8 = null, tip: []const u8 = "", style: TextStyle = .body, external: bool = false }) bool {
    const w = @min(rect.w, textWidth(ui, str, o.style) + if (o.external) iconSize(ui) + 2 else 0);
    const r = Rect.init(rect.x, rect.y, w, rect.h);
    const i = ui.interact(r, key, .{ .role = .link, .label = str, .disabled = o.disabled, .tip = o.tip });
    if (!i.visible) return i.clicked;
    const ink = if (i.enabled) ui.theme.tone(.accent).ink else ui.theme.faint;
    var row = layout.row(r, .{ .gap = 2 });
    if (o.external) icon(ui, row.last(iconSize(ui)), .external, iconSize(ui) * 0.85, ink);
    ui.ok(ui.sys.label(ui.list, row.rest(), str, ui.theme.style(o.style), ink, .start));
    const m = ui.sys.metrics(ui.theme.style(o.style));
    if (i.hover and i.enabled) ui.ok(ui.list.rect(Rect.init(r.x, r.y + (r.h + m.cap_height) / 2 + 2, row.rest().w, 1), ink));
    focusRing(ui, layout.center(r, 1e6, @min(r.h, m.cap_height * 2)).inset(-1), 4, i);
    return i.clicked;
}

// ── Switches ────────────────────────────────────────────────────────────────

pub const CheckOptions = struct {
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
    /// Checkbox: some of what it stands for is on.
    mixed: bool = false,
    /// Toggle: the switch at the far end, as in settings.
    end: bool = false,
    /// For screen readers when the label is drawn elsewhere.
    name: []const u8 = "",
};

/// An on/off switch with its label; true when it changed.
pub fn toggle(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, value: *bool, o: CheckOptions) bool {
    const i = ui.interact(rect, key, .{ .role = .toggle, .label = if (o.name.len != 0) o.name else str, .disabled = o.disabled, .tip = o.tip, .checked = value.* != false });
    if (i.clicked) flip(ui, value);
    if (!i.visible) return i.clicked;
    const t = ui.theme;
    const h = @round(t.options.font_size * 1.36);
    const w = @round(h * 1.8);
    var row = layout.row(rect, .{ .gap = t.gap });
    const r = layout.center(if (o.end) row.last(w) else row.next(w), w, h);
    const k = ui.ease(i.id, "on", if (value.*) 1 else 0, 140);
    ui.ok(t.inset(ui.list, r, h / 2, t.edge(t.accent, 0.3)));
    if (k > 0) {
        ui.ok(ui.list.gradient(r, h / 2, alpha(t.fill, k), alpha(canvas.mix(t.fill, t.accent2, 0.35), k), .right));
        if (t.glow > 0 and i.enabled) ui.ok(ui.list.glow(r, h / 2, 6, alpha(t.accent, 0.22 * k * t.glow)));
    }
    if (t.options.mode == .contrast) ui.ok(ui.list.outline(r, h / 2, 1, t.text));
    const knob = h / 2 - 3;
    const cx = r.x + h / 2 + (w - h) * k;
    ui.ok(ui.list.circle(cx, r.y + h / 2, knob + @as(f32, if (i.hover and i.enabled) 0.7 else 0), if (!i.enabled) t.faint else if (t.options.mode == .light) canvas.mix(t.muted, .{ 1, 1, 1, 1 }, k) else canvas.mix(t.muted, t.on_fill, k)));
    ui.ok(ui.sys.label(ui.list, row.rest(), str, t.style(.body), if (i.enabled) t.text else t.faint, .start));
    focusRing(ui, r, h / 2, i);
    return i.clicked;
}

fn flip(ui: *Ui, value: *bool) void {
    value.* = !value.*;
    ui.again();
}

pub fn checkbox(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, value: *bool, o: CheckOptions) bool {
    const i = ui.interact(rect, key, .{ .role = .checkbox, .label = if (o.name.len > 0) o.name else str, .value = if (o.mixed) "mixed" else "", .disabled = o.disabled, .tip = o.tip, .checked = value.* });
    if (i.clicked) flip(ui, value);
    if (!i.visible) return i.clicked;
    const t = ui.theme;
    const s = @round(t.options.font_size * 1.25);
    var row = layout.row(rect, .{ .gap = @round(t.gap * 0.9) });
    const box = layout.center(row.next(s), s, s);
    checkMark(ui, box, value.*, o.mixed, i);
    ui.ok(ui.sys.label(ui.list, row.rest(), str, t.style(.body), if (i.enabled) t.text else t.faint, .start));
    focusRing(ui, box, 5, i);
    return i.clicked;
}

/// The box of a checkbox alone (tables and menus draw it too).
pub fn checkMark(ui: *Ui, r: Rect, on: bool, mixed: bool, i: ui_mod.Inter) void {
    const t = ui.theme;
    const radius = r.h * 0.28;
    if (on or mixed) {
        ui.ok(t.button(ui.list, r, radius, t.fill, if (i.enabled) .idle else .disabled));
        ui.ok(icons.draw(ui.list, if (mixed) .minus else .check, r.x + r.w * 0.12, r.y + r.h * 0.12, r.w * 0.76, if (i.enabled) t.on_fill else t.faint));
    } else ui.ok(t.inset(ui.list, r, radius, if (i.hover and i.enabled) t.accent else t.edge(t.text, 0.25)));
}

// ── One of several ──────────────────────────────────────────────────────────

/// Arrow keys on the focused part of a group; the new index, if it moved.
fn rove(ui: *Ui, me: ui_mod.Id, at: usize, choices: []const Choice) ?usize {
    const n = choices.len;
    var step: isize = 0;
    var from: isize = @intCast(at);
    if (ui.press(me, .right) or ui.press(me, .down)) step = 1;
    if (ui.press(me, .left) or ui.press(me, .up)) step = -1;
    if (ui.press(me, .home)) {
        step = 1;
        from = -1;
    }
    if (ui.press(me, .end)) {
        step = -1;
        from = @intCast(n);
    }
    if (step == 0) return null;
    var to = from;
    for (0..n) |_| {
        to = @mod(to + step, @as(isize, @intCast(n)));
        const k: usize = @intCast(to);
        if (choices[k].disabled == null) return if (k == at) null else k;
    }
    return null;
}

/// The part of a group that is a tab stop: the chosen one, or the first that
/// can be chosen.
fn stopOf(choices: []const Choice, value: usize) usize {
    if (value < choices.len and choices[value].disabled == null) return value;
    for (choices, 0..) |c, k| if (c.disabled == null) return k;
    return 0;
}

pub const GroupOptions = struct {
    /// The whole group is off.
    disabled: ?[]const u8 = null,
    /// What the choice is about, for screen readers.
    name: []const u8 = "",
};

/// Rows of radio buttons, each `theme.row` high (a Choice's detail is drawn
/// after its label); true when the value changed.
pub fn radio(ui: *Ui, rect: Rect, key: []const u8, choices: []const Choice, value: *usize, o: GroupOptions) bool {
    ui.push(key);
    defer ui.pop();
    ui.describe(rect, "", .{ .role = .group, .label = o.name });
    const t = ui.theme;
    const stop = stopOf(choices, value.*);
    var col = layout.column(rect, .{});
    var changed = false;
    const was = value.*;
    for (choices, 0..) |c, k| {
        const r = col.next(t.row);
        const i = ui.interact(r, ui.print("{d}", .{k}), .{ .role = .radio, .label = c.label, .disabled = o.disabled orelse c.disabled, .focus = if (k == stop) .tab else .click, .checked = k == was });
        var to: ?usize = if (i.clicked and k != was) k else null;
        if (i.focused) {
            if (rove(ui, i.id, k, choices)) |n| {
                to = n;
                ui.moveFocus(ui.id(ui.print("{d}", .{n})));
            }
        }
        if (to) |n| {
            value.* = n;
            changed = true;
            ui.again();
        }
        if (!i.visible) continue;
        const s = @round(t.options.font_size * 1.25);
        var row = layout.row(r, .{ .gap = @round(t.gap * 0.9) });
        const b = layout.center(row.next(s), s, s);
        const on = ui.ease(i.id, "on", if (k == was) 1 else 0, 120);
        ui.ok(t.inset(ui.list, b, s / 2, if (k == was) t.accent else if (i.hover and i.enabled) t.accent else t.edge(t.text, 0.25)));
        if (on > 0) ui.ok(ui.list.circle(b.x + s / 2, b.y + s / 2, s * 0.27 * on, if (i.enabled) t.tone(.accent).ink else t.faint));
        const w = @min(row.rest().w, textWidth(ui, c.label, .body));
        ui.ok(ui.sys.label(ui.list, row.next(w), c.label, t.style(.body), if (i.enabled) t.text else t.faint, .start));
        if (c.detail.len > 0) ui.ok(ui.sys.label(ui.list, row.rest(), c.detail, t.style(.small), if (i.enabled) t.muted else t.faint, .start));
        focusRing(ui, b, s / 2, i);
    }
    return changed;
}

/// A row of choices in one pill; true when the value changed.
pub fn segmented(ui: *Ui, rect: Rect, key: []const u8, choices: []const Choice, value: *usize, o: GroupOptions) bool {
    return bar(ui, rect, key, choices, value, o, false);
}

/// The headings of pages that share a place; draw the page of `value.*`.
pub fn tabs(ui: *Ui, rect: Rect, key: []const u8, choices: []const Choice, value: *usize, o: GroupOptions) bool {
    return bar(ui, rect, key, choices, value, o, true);
}

fn bar(ui: *Ui, rect: Rect, key: []const u8, choices: []const Choice, value: *usize, o: GroupOptions, is_tabs: bool) bool {
    ui.push(key);
    defer ui.pop();
    ui.describe(rect, "", .{ .role = .group, .label = o.name });
    if (choices.len == 0) return false;
    const t = ui.theme;
    const radius = t.radius;
    const inner = if (is_tabs) rect else rect.inset(3);
    const was = value.*;
    // Tabs are as wide as their words. The parts of a pill are equal while the
    // longest word fits so, else they share the room as their words need it.
    const parts: f32 = @floatFromInt(choices.len);
    var wants: f32 = 0;
    var widest: f32 = 0;
    for (choices) |c| {
        const w = partWidth(ui, c);
        wants += w;
        widest = @max(widest, w);
    }
    const equal = !is_tabs and widest * parts <= inner.w;
    const shrink = if (wants > inner.w) inner.w / wants else 1;
    const spare = if (is_tabs or wants > inner.w) 0 else (inner.w - wants) / parts;
    if (!is_tabs) ui.ok(t.inset(ui.list, rect, radius, t.edge(t.accent, 0.3))) else ui.ok(ui.list.rect(Rect.init(rect.x, rect.bottom() - 1, rect.w, 1), t.edge(t.accent, 0.2)));
    // The mark slides to the chosen part.
    var x = inner.x;
    var spot: ?Rect = null;
    for (choices, 0..) |c, k| {
        const w = if (equal) inner.w / parts else partWidth(ui, c) * shrink + spare;
        if (k == was) spot = Rect.init(x, inner.y, w, inner.h);
        x += w;
    }
    if (spot) |s| {
        const me = ui.id("mark");
        const mx = inner.x + ui.ease(me, "x", s.x - inner.x, 160);
        const mw = ui.ease(me, "w", s.w, 160);
        const m = Rect.init(mx, s.y, mw, s.h);
        if (is_tabs) {
            const line = Rect.init(m.x + 6, rect.bottom() - 2, @max(0, m.w - 12), 2);
            ui.ok(ui.list.gradient(line, 1, t.accent, t.accent2, .right));
            if (t.glow > 0) ui.ok(ui.list.glow(line, 1, 6, alpha(t.accent, 0.3 * t.glow)));
        } else if (o.disabled == null) {
            ui.ok(t.button(ui.list, m, radius - 2, t.fill, .idle));
        } else ui.ok(ui.list.roundRect(m, radius - 2, t.raised));
    }
    const stop = stopOf(choices, was);
    var changed = false;
    x = inner.x;
    for (choices, 0..) |c, k| {
        const w = if (equal) inner.w / parts else partWidth(ui, c) * shrink + spare;
        const r = Rect.init(x, inner.y, w, inner.h);
        x += w;
        const i = ui.interact(r, ui.print("{d}", .{k}), .{ .role = if (is_tabs) .tab else .radio, .label = c.label, .tip = c.detail, .disabled = o.disabled orelse c.disabled, .focus = if (k == stop) .tab else .click, .selected = k == was, .checked = if (is_tabs) null else k == was });
        var to: ?usize = if (i.clicked and k != was) k else null;
        if (i.focused) {
            if (rove(ui, i.id, k, choices)) |n| {
                to = n;
                ui.moveFocus(ui.id(ui.print("{d}", .{n})));
            }
        }
        if (to) |n| {
            value.* = n;
            changed = true;
            ui.again();
        }
        if (!i.visible) continue;
        const face = if (is_tabs) Rect.init(r.x, r.y + 2, r.w, r.h - 6) else r;
        if (k != was) wash(ui, face, radius - 2, i);
        const ink = if (!i.enabled) t.faint else if (k == was) (if (is_tabs) t.text else t.on_fill) else if (i.hover) t.text else t.muted;
        content(ui, r, c.label, .{ .icon = c.icon }, ink, c.label.len == 0);
        focusRing(ui, face, radius - 2, i);
    }
    return changed;
}

/// The room that `segmented` needs to show every word whole.
pub fn segmentedWidth(ui: *Ui, choices: []const Choice) f32 {
    var w: f32 = 6;
    for (choices) |c| w += partWidth(ui, c);
    return @ceil(w);
}

fn partWidth(ui: *Ui, c: Choice) f32 {
    return textWidth(ui, c.label, .strong) + 2 * ui.theme.pad + if (c.icon != null) iconSize(ui) + ui.theme.gap else 0;
}

// ── Small signs ─────────────────────────────────────────────────────────────

fn badgeHeight(ui: *const Ui) f32 {
    return @round(ui.theme.options.font_size * 1.5);
}

pub fn badgeWidth(ui: *Ui, str: []const u8) f32 {
    return textWidth(ui, str, .tiny) + badgeHeight(ui);
}

/// A coloured pill at the start of `rect`, in the middle of its height.
pub fn badge(ui: *Ui, rect: Rect, str: []const u8, tone: Tone) void {
    ui.describe(rect, "", .{ .role = .status, .label = str });
    if (!ui.list.visible(rect)) return;
    const h = @min(rect.h, badgeHeight(ui));
    const r = Rect.init(rect.x, @round(rect.y + (rect.h - h) / 2), @min(rect.w, badgeWidth(ui, str)), h);
    const c = ui.theme.tone(tone);
    ui.ok(ui.list.roundRect(r, h / 2, c.fill));
    ui.ok(ui.list.outline(r, h / 2, 1, c.line));
    ui.ok(ui.sys.label(ui.list, layout.padded(r, h * 0.4, 0, h * 0.4, 0), str, ui.theme.style(.tiny), c.on_fill, .center));
}

/// A round picture, or the first letters of `name`.
pub fn avatar(ui: *Ui, rect: Rect, name: []const u8, o: struct { image: canvas.ImageId = .none, icon: ?Icon = null }) void {
    const s = @min(rect.w, rect.h);
    const r = layout.center(rect, s, s);
    ui.describe(r, "", .{ .role = .image, .label = name });
    if (s < 4 or !ui.list.visible(r)) return;
    const t = ui.theme;
    if (o.image != .none) {
        ui.ok(ui.list.image(o.image, r, .{ .radius = s / 2 }));
        return ui.ok(ui.list.outline(r, s / 2, 1, t.edge(t.accent, 0.4)));
    }
    const hue = t.series[@intCast(std.hash.Wyhash.hash(3, name) % t.series.len)];
    const dark = canvas.mix(hue, .{ 0.05, 0.05, 0.12, 1 }, 0.62);
    ui.ok(ui.list.gradient(r, s / 2, canvas.mix(dark, hue, 0.12), dark, .diagonal));
    ui.ok(ui.list.outline(r, s / 2, 1, alpha(hue, 0.6)));
    if (o.icon) |which| return icon(ui, r, which, s * 0.58, .{ 1, 1, 1, 1 });
    // The first letter of the first word and of the last.
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    var words = std.mem.tokenizeScalar(u8, name, ' ');
    var last: []const u8 = "";
    var count: usize = 0;
    while (words.next()) |w| {
        if (count == 0) n += copyFirst(w, buf[0..32]) else last = w;
        count += 1;
    }
    if (count > 1) n += copyFirst(last, buf[n..][0..32]);
    ui.ok(ui.sys.label(ui.list, r, buf[0..n], .{ .size = s * 0.38, .weight = .medium }, .{ 1, 1, 1, 1 }, .center));
}

fn copyFirst(w: []const u8, out: []u8) usize {
    const n = text.unicode.next(w, 0);
    if (n > out.len) return 0;
    if (n == 1) out[0] = std.ascii.toUpper(w[0]) else @memcpy(out[0..n], w[0..n]);
    return n;
}

/// Key caps, at the end (right) of `rect`.
pub fn keys(ui: *Ui, rect: Rect, s: input.Shortcut) void {
    var buf: [40]u8 = undefined;
    const name = s.text(&buf) catch return;
    ui.describe(rect, "", .{ .role = .text, .label = name });
    if (!ui.list.visible(rect)) return;
    const t = ui.theme;
    const h = @round(t.options.font_size * 1.45);
    var row = layout.row(rect, .{ .gap = 3 });
    var end = name.len;
    while (end > 0) {
        // (a "+" at the very end is the key itself)
        const from = if (std.mem.lastIndexOfScalar(u8, name[0..end -| 1], '+')) |p| p + 1 else 0;
        const cap = name[from..end];
        const r = layout.center(row.last(@max(h, textWidth(ui, cap, .tiny) + 10)), 1e6, h);
        ui.ok(ui.list.roundRect(r, 4, t.raised));
        ui.ok(ui.list.outline(r, 4, 1, t.edge(t.text, 0.2)));
        ui.ok(ui.list.rect(Rect.init(r.x + 3, r.bottom() - 2, r.w - 6, 1), t.edge(t.text, 0.3)));
        ui.ok(ui.sys.label(ui.list, r, cap, t.style(.tiny), t.muted, .center));
        end = from -| 1;
    }
}

pub fn keysWidth(ui: *Ui, s: input.Shortcut) f32 {
    var buf: [40]u8 = undefined;
    const name = s.text(&buf) catch return 0;
    const h = @round(ui.theme.options.font_size * 1.45);
    var w: f32 = 0;
    var end = name.len;
    while (end > 0) {
        const from = if (std.mem.lastIndexOfScalar(u8, name[0..end -| 1], '+')) |p| p + 1 else 0;
        w += @max(h, textWidth(ui, name[from..end], .tiny) + 10) + 3;
        end = from -| 1;
    }
    return w - 3;
}

// ── Waiting ─────────────────────────────────────────────────────────────────

fn percent(ui: *Ui, value: ?f32) []const u8 {
    return if (value) |v| ui.print("{d:.0}%", .{std.math.clamp(v, 0, 1) * 100}) else "";
}

/// A bar filled from 0 to 1, or moving while the length is unknown (null).
pub fn progress(ui: *Ui, rect: Rect, name: []const u8, value: ?f32, tone: Tone) void {
    ui.describe(rect, "", .{ .role = .progress, .label = name, .value = percent(ui, value) });
    if (!ui.list.visible(rect)) return;
    const t = ui.theme;
    const h = @min(rect.h, 6);
    const r = Rect.init(rect.x, @round(rect.y + (rect.h - h) / 2), rect.w, h);
    ui.ok(ui.list.roundRect(r, h / 2, t.well));
    ui.ok(ui.list.outline(r, h / 2, 1, t.edge(t.accent, 0.2)));
    const c = t.tone(tone).solid;
    const to = if (tone == .accent) t.accent2 else canvas.mix(c, t.text, 0.25);
    var fill = r;
    if (value) |v| {
        fill.w = r.w * std.math.clamp(v, 0, 1);
        if (fill.w < 0.5) return;
        fill.w = @max(fill.w, h);
    } else if (t.motion) {
        const phase = @as(f32, @floatFromInt(ui.now % 1600)) / 1600;
        const x0 = r.x + r.w * (phase * 1.4 - 0.4);
        fill = Rect.init(x0, r.y, r.w * 0.4, h).intersect(r);
        ui.again();
    } else return ui.ok(ui.list.gradient(r, h / 2, alpha(c, 0.45), alpha(to, 0.45), .right));
    if (fill.w <= 0) return;
    ui.ok(ui.list.gradient(fill, h / 2, c, to, .right));
    if (t.glow > 0) ui.ok(ui.list.glow(fill, h / 2, 7, alpha(to, 0.32 * t.glow)));
}

/// The same as a ring; with room inside, it shows the number.
pub fn ring(ui: *Ui, rect: Rect, name: []const u8, value: ?f32, tone: Tone) void {
    ui.describe(rect, "", .{ .role = .progress, .label = name, .value = percent(ui, value) });
    if (!ui.list.visible(rect)) return;
    const t = ui.theme;
    const s = @min(rect.w, rect.h);
    const w = @max(1.5, s * 0.1);
    const cx = rect.x + rect.w / 2;
    const cy = rect.y + rect.h / 2;
    const radius = s / 2 - w / 2;
    const c = t.tone(tone).solid;
    const full = 2 * std.math.pi;
    ui.ok(ui.list.arc(cx, cy, radius, 0, full, w, canvas.mix(t.well, t.stroke, 0.5)));
    if (value) |v| {
        const k = std.math.clamp(v, 0, 1);
        if (k > 0) ui.ok(ui.list.arc(cx, cy, radius, -full / 4.0, -full / 4.0 + full * k, w, c));
        if (s >= 40) ui.ok(ui.sys.label(ui.list, rect, percent(ui, value), .{ .size = s * 0.25, .weight = .medium }, t.text, .center));
    } else {
        const turn = if (t.motion) @as(f32, @floatFromInt(ui.now % 900)) / 900 * full else 0;
        ui.ok(ui.list.arc(cx, cy, radius, turn, turn + full * 0.28, w, c));
        if (t.motion) ui.again();
    }
}

/// The shape of something still loading.
pub fn skeleton(ui: *Ui, rect: Rect, radius: f32) void {
    ui.describe(rect, "", .{ .role = .status, .label = "loading" });
    if (!ui.list.visible(rect)) return;
    const c = ui.theme.press;
    var k: f32 = 1;
    if (ui.theme.motion) {
        const phase = @as(f32, @floatFromInt(ui.now % 1500)) / 1500;
        k = 0.7 + 0.45 * @sin(phase * 2 * std.math.pi);
        ui.again();
    }
    ui.ok(ui.list.roundRect(rect, radius, alpha(c, c[3] * k)));
}

// ── Larger pieces ───────────────────────────────────────────────────────────

pub const CardOptions = struct {
    selected: bool = false,
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
};

/// A sheet that acts as one button; draw what is on it afterwards (buttons
/// on it work). `name` says what it is.
pub fn card(ui: *Ui, rect: Rect, key: []const u8, name: []const u8, o: CardOptions) ui_mod.Inter {
    const i = ui.interact(rect, key, .{ .role = .card, .label = name, .disabled = o.disabled, .tip = o.tip, .selected = o.selected });
    if (!i.visible) return i;
    const t = ui.theme;
    ui.ok(t.sheet(ui.list, rect, t.panel_radius, t.raised, if (i.hover and i.enabled) 7 else 3));
    wash(ui, rect, t.panel_radius, i);
    if (o.selected) {
        ui.ok(ui.list.roundRect(rect, t.panel_radius, alpha(t.chosen, t.chosen[3] * 0.6)));
        ui.ok(ui.list.outline(rect, t.panel_radius, 1.5, t.accent));
    }
    focusRing(ui, rect, t.panel_radius, i);
    return i;
}

/// The header of a part that opens and closes. Returns 0 (closed) to 1
/// (open): draw the body when above 0, that much of its height.
pub fn collapsible(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, open: *bool, o: struct { detail: []const u8 = "", icon: ?Icon = null, disabled: ?[]const u8 = null }) f32 {
    const i = ui.interact(rect, key, .{ .role = .button, .label = str, .value = o.detail, .disabled = o.disabled, .expanded = open.* });
    if (i.clicked) flip(ui, open);
    if (i.focused and !open.* and ui.press(i.id, .right)) flip(ui, open);
    if (i.focused and open.* and ui.press(i.id, .left)) flip(ui, open);
    const k = ui.ease(i.id, "open", if (open.*) 1 else 0, 150);
    if (!i.visible) return k;
    const t = ui.theme;
    wash(ui, rect, t.radius, i);
    var row = layout.row(layout.padded(rect, 6, 0, 8, 0), .{ .gap = @round(t.gap * 0.8) });
    const s = iconSize(ui);
    arrow(ui, row.next(s), k, if (i.enabled) t.muted else t.faint);
    if (o.icon) |which| icon(ui, row.next(s), which, s, if (i.enabled) t.muted else t.faint);
    if (o.detail.len > 0) {
        const w = @min(row.rest().w * 0.5, textWidth(ui, o.detail, .small));
        ui.ok(ui.sys.label(ui.list, row.last(w), o.detail, t.style(.small), t.muted, .right));
    }
    ui.ok(ui.sys.label(ui.list, row.rest(), str, t.style(.strong), if (i.enabled) t.text else t.faint, .start));
    focusRing(ui, rect, t.radius, i);
    return k;
}

/// A chevron turning from right (0) to down (1).
pub fn arrow(ui: *Ui, rect: Rect, k: f32, color: Color) void {
    const a = k * std.math.pi / 2;
    const cx = rect.x + rect.w / 2;
    const cy = rect.y + rect.h / 2;
    const s = ui.theme.options.font_size * 0.27;
    const c = @cos(a);
    const n = @sin(a);
    var pts: [3]canvas.Vec2 = undefined;
    for (&pts, [3][2]f32{ .{ -0.5, -1 }, .{ 0.5, 0 }, .{ -0.5, 1 } }) |*p, v| p.* = .{ .x = cx + s * (v[0] * c - v[1] * n), .y = cy + s * (v[0] * n + v[1] * c) };
    ui.ok(ui.list.polyline(&pts, 1.5, color));
}

/// Nothing here yet: what would be, and a button to get there (empty: none).
pub fn emptyState(ui: *Ui, rect: Rect, key: []const u8, which: Icon, title: []const u8, detail: []const u8, action: []const u8) bool {
    return state(ui, rect, key, which, title, detail, action, ui.theme.tone(.accent).ink, .normal);
}

/// Something failed: what, why, and a button to try again.
pub fn errorState(ui: *Ui, rect: Rect, key: []const u8, title: []const u8, detail: []const u8) bool {
    return state(ui, rect, key, .warning, title, detail, "Try again", ui.theme.tone(.bad).ink, .primary);
}

fn state(ui: *Ui, rect: Rect, key: []const u8, which: Icon, title: []const u8, detail: []const u8, action: []const u8, ink: Color, kind: ButtonOptions.Kind) bool {
    const t = ui.theme;
    const s = @round(t.options.font_size * 3.4);
    const w = @min(rect.w, t.options.font_size * 27);
    const body = textHeight(ui, detail, .body, w);
    const head = textHeight(ui, title, .title, w);
    const with = action.len > 0;
    const h = s + t.pad + head + 4 + body + if (with) t.pad + t.control else 0;
    var col = layout.column(Rect.init(rect.x + (rect.w - w) / 2, rect.y + @max(0, (rect.h - h) / 2), w, @max(h, rect.h)), .{});
    const spot = layout.center(col.next(s), s, s);
    ui.ok(ui.list.roundRect(spot, s / 2, alpha(ink, 0.10)));
    ui.ok(ui.list.outline(spot, s / 2, 1, alpha(ink, 0.35)));
    icon(ui, spot, which, s * 0.5, ink);
    col.skip(t.pad);
    _ = paragraph(ui, col.next(head), title, .{ .style = .title, .alignment = .center });
    col.skip(4);
    _ = paragraph(ui, col.next(body), detail, .{ .muted = true, .alignment = .center });
    if (!with) return false;
    col.skip(t.pad);
    return button(ui, layout.center(col.next(t.control), buttonWidth(ui, action, kind == .primary), t.control), key, action, .{ .kind = kind, .icon = if (kind == .primary) .refresh else null });
}

/// "< 1 ... 4 [5] 6 ... 20 >"; `page.*` counts from 0. True when it changed.
pub fn pagination(ui: *Ui, rect: Rect, key: []const u8, page: *usize, count: usize) bool {
    ui.push(key);
    defer ui.pop();
    ui.describe(rect, "", .{ .role = .group, .label = "Pages", .value = ui.print("{d} of {d}", .{ page.* + 1, count }) });
    const s = @min(rect.h, ui.theme.control);
    var row = layout.row(rect, .{ .gap = 3 });
    const was = page.*;
    var to = was;
    if (iconButton(ui, layout.center(row.next(s), s, s), "previous", .chevron_left, "Previous page", .{ .disabled = if (was == 0) "This is the first page" else null })) to = was - 1;
    // As many numbers as fit; always the first, the last and the current.
    const cell = @max(s, textWidth(ui, ui.print("{d}", .{count}), .strong) + 12);
    const slots: usize = @intFromFloat(@max(1, @floor((rect.w - 2 * (s + 3)) / (cell + 3))));
    const all = count <= slots;
    var last: usize = 0;
    for (0..count) |k| {
        const near = if (k > was) k - was else was - k;
        const span = if (slots >= 7) (slots - 5) / 2 else 0;
        const show = all or k == was or (slots >= 5 and (k == 0 or k + 1 == count)) or near <= span;
        if (!show) continue;
        if (k > 0 and last + 1 != k and slots >= 5) ui.ok(ui.sys.label(ui.list, row.next(cell), "…", ui.theme.style(.body), ui.theme.muted, .center));
        last = k;
        const name = ui.print("{d}", .{k + 1});
        if (press(ui, layout.center(row.next(cell), cell, s), name, name, .{ .kind = .quiet, .selected = k == was }, false).clicked) to = k;
    }
    if (iconButton(ui, layout.center(row.next(s), s, s), "next", .chevron_right, "Next page", .{ .disabled = if (was + 1 >= count) "This is the last page" else null })) to = was + 1;
    if (to == was) return false;
    page.* = to;
    ui.again();
    return true;
}

pub const SelectableOptions = struct {
    selected: bool = false,
    icon: ?Icon = null,
    detail: []const u8 = "",
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
    role: ui_mod.Role = .list_item,
    /// Steps to the right.
    level: u8 = 0,
    /// Space kept free at the end for buttons of your own.
    end_space: f32 = 0,
};

/// A row of a list or a sidebar.
pub fn selectable(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, o: SelectableOptions) ui_mod.Inter {
    const i = ui.interact(rect, key, .{ .role = o.role, .label = str, .value = o.detail, .disabled = o.disabled, .tip = o.tip, .selected = o.selected });
    if (!i.visible) return i;
    rowFace(ui, rect, o.selected, i);
    const t = ui.theme;
    var row = layout.row(layout.padded(rect, t.gap + @as(f32, @floatFromInt(o.level)) * t.pad, 0, t.gap + o.end_space, 0), .{ .gap = t.gap });
    rowText(ui, &row, str, o.icon, o.detail, i.enabled, o.selected);
    return i;
}

/// The background of a row, and its focus ring.
pub fn rowFace(ui: *Ui, rect: Rect, selected: bool, i: ui_mod.Inter) void {
    const t = ui.theme;
    if (selected) {
        ui.ok(ui.list.roundRect(rect, 7, t.chosen));
        ui.ok(ui.list.outline(rect, 7, 1, alpha(t.accent, 0.35)));
    }
    wash(ui, rect, 7, i);
    if (i.ring) ui.ok(ui.list.outline(rect, 7, 1.5, t.focus));
}

/// Icon, label and quiet detail along a row.
pub fn rowText(ui: *Ui, row: *layout.Stack, str: []const u8, which: ?Icon, detail: []const u8, enabled: bool, selected: bool) void {
    const t = ui.theme;
    const s = iconSize(ui);
    if (which) |w| icon(ui, row.next(s), w, s, if (!enabled) t.faint else if (selected) t.tone(.accent).ink else t.muted);
    if (detail.len > 0) {
        const w = @min(textWidth(ui, detail, .small), @max(row.rest().w - textWidth(ui, str, .body) - row.gap, row.rest().w * 0.4));
        ui.ok(ui.sys.label(ui.list, row.last(w), detail, t.style(.small), if (enabled) t.muted else t.faint, .right));
    }
    ui.ok(ui.sys.label(ui.list, row.rest(), str, t.style(.body), if (enabled) t.text else t.faint, .start));
}

/// A settings line: name and help at the start, room for the control at the
/// end (`width` wide, `theme.control` high); on a narrow page the control
/// goes below. Returns the control's place. Make it formRowHeight high.
pub fn formRow(ui: *Ui, rect: Rect, name: []const u8, help: []const u8, width: f32) Rect {
    const t = ui.theme;
    const narrow = rect.w < width + t.options.font_size * 16;
    var side = rect;
    var control: Rect = undefined;
    if (narrow) {
        control = Rect.init(rect.x, rect.bottom() - t.control - 4, @min(rect.w, width), t.control);
        side.h = rect.h - t.control - 4;
    } else {
        control = Rect.init(rect.right() - width, @round(rect.y + (rect.h - t.control) / 2), width, t.control);
        side.w = rect.w - width - t.pad * 1.5;
    }
    const lead = t.leading(.body);
    const more = if (help.len > 0) textHeight(ui, help, .small, side.w) else 0;
    const top = if (narrow) side.y else side.y + @max(0, (side.h - lead - more) / 2);
    label(ui, Rect.init(side.x, @round(top), side.w, lead), name, .{ .style = .strong });
    if (help.len > 0) _ = paragraph(ui, Rect.init(side.x, @round(top) + lead, side.w, more), help, .{ .style = .small, .muted = true });
    return control;
}

pub fn formRowHeight(ui: *Ui, page_w: f32, help: []const u8, width: f32) f32 {
    const t = ui.theme;
    const narrow = page_w < width + t.options.font_size * 16;
    const w = if (narrow) page_w else page_w - width - t.pad * 1.5;
    const words = t.leading(.body) + if (help.len > 0) textHeight(ui, help, .small, w) else 0;
    return if (narrow) words + t.control + 12 else @max(words, t.control) + 12;
}
