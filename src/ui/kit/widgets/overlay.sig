//! What appears above the page: menus, popovers, dialogs, side sheets and
//! toasts. They close with Escape or a click beside them, keep the keyboard
//! inside while open, and give it back when they go.

const std = @import("std");
const canvas = @import("../canvas.sig");
const input = @import("../input.sig");
const icons = @import("icons.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const themes = @import("theme.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const alpha = canvas.withAlpha;

// ── Menus ───────────────────────────────────────────────────────────────────

pub const MenuItem = struct {
    /// What the menu call returns when it is chosen.
    id: u32 = 0,
    label: []const u8 = "",
    icon: ?icons.Icon = null,
    /// Only shown; the application acts on it with ui.shortcut.
    shortcut: ?input.Shortcut = null,
    disabled: ?[]const u8 = null,
    checked: ?bool = null,
    danger: bool = false,
    /// A line between groups; everything else is ignored.
    separator: bool = false,
    items: []const MenuItem = &.{},
};

const DEPTH = 4;
const MenuState = struct {
    /// Which item's submenu is open at each level; 255: none.
    open: [DEPTH]u8 = @splat(255),
    /// Focus the first item of this level when it is drawn.
    enter: u8 = 255,
};

/// A button that opens a menu; the chosen item's id.
pub fn menuButton(ui: *Ui, rect: Rect, key: []const u8, str: []const u8, items: []const MenuItem, o_: basic.ButtonOptions) ?u32 {
    ui.push(key);
    defer ui.pop();
    const me = ui.id("menu");
    var o = o_;
    const bare = str.len == 0 or (o.icon != null and rect.w <= rect.h * 1.2);
    if (!bare and o.icon_end == null) o.icon_end = .chevron_down;
    if (bare and o.kind == .normal) o.kind = .quiet;
    if (bare and o.tip.len == 0) o.tip = str;
    o.expanded = ui.isOpen(me);
    const i = basic.press(ui, rect, "button", str, o, bare);
    if (i.clicked or (i.focused and ui.press(i.id, .down))) {
        if (ui.isOpen(me)) ui.closeOverlay(me) else ui.openOverlay(me, i.id);
    }
    return menu(ui, "menu", ui.outward(rect), items);
}

/// Right-click (or the Menu key, or Shift+F10) on widget `i` opens a menu at
/// the pointer; the chosen item's id.
pub fn contextMenu(ui: *Ui, i: ui_mod.Inter, key: []const u8, items: []const MenuItem) ?u32 {
    const me = ui.id(key);
    // (a place in the window, also when it is opened from an island)
    const at = ui.keep(me, "at", Rect, .{});
    const by_key = i.focused and (ui.press(i.id, .menu) or ui.pressWith(i.id, .{ .shift = true }, .f10));
    if (i.right_clicked or by_key) {
        at.* = ui.outward(if (by_key) Rect.init(i.rect.x + 12, i.rect.y + @min(i.rect.h, 24), 1, 1) else Rect.init(ui.mouse.x, ui.mouse.y - 5, 1, 1));
        if (by_key) ui.keyboard = true;
        ui.openOverlay(me, 0);
    }
    return menu(ui, key, at.*, items);
}

/// The menu `key`, below `anchor`, while it is open (ui.openPopover opens
/// it; menuButton and contextMenu do all of this themselves).
pub fn menu(ui: *Ui, key: []const u8, anchor: Rect, items: []const MenuItem) ?u32 {
    const me = ui.id(key);
    if (!ui.beginOverlay(me, .{})) return null;
    defer ui.endOverlay();
    ui.push(key);
    defer ui.pop();
    const st = ui.keep(me, "menu", MenuState, .{});
    if (ui.overlayAge(me) == 0) st.* = .{};
    var picked: ?u32 = null;
    level(ui, me, anchor, .below, items, 0, st, &picked);
    if (picked != null) ui.closeAll();
    return picked;
}

fn level(ui: *Ui, me: ui_mod.Id, anchor: Rect, side: Ui.Side, items: []const MenuItem, depth: u8, st: *MenuState, picked: *?u32) void {
    const t = ui.theme;
    const row_h = @round(t.row * 0.92);
    const line_h: f32 = 9;
    const s = basic.iconSize(ui);
    var w: f32 = 120;
    var h: f32 = 8;
    var lead = false;
    for (items) |m| {
        if (m.separator) {
            h += line_h;
            continue;
        }
        h += row_h;
        lead = lead or m.icon != null or m.checked != null;
        const tail = if (m.shortcut) |k| basic.keysWidth(ui, k) + 24 else if (m.items.len > 0) s + 12 else 0;
        w = @max(w, basic.textWidth(ui, m.label, .body) + tail);
    }
    w = @min(w + (if (lead) s + t.gap else 0) + 2 * t.gap + 10, t.options.font_size * 30);
    const r = ui.place(anchor, w, h, side);
    _ = ui.popupSheet(me, r);
    ui.describe(r, "", .{ .role = .menu, .label = "Menu" });
    var area: ?@import("scroll.sig").Area = if (r.h < h) ui.scroll(r.inset(2), "scroll", .{ .pad = 2 }) else null;
    var col = layout.page(if (area) |a| a.content else r.inset(4), 0);
    var first: ?ui_mod.Id = null;
    var sub: ?struct { rect: Rect, k: u8 } = null;
    for (items, 0..) |m, k| {
        if (m.separator) {
            ui.ok(t.divider(ui.list, col.x + 4, col.next(line_h).y + 4, col.w - 8));
            continue;
        }
        const at = col.next(row_h);
        const name = ui.print("{d}", .{k});
        const has = m.items.len > 0 and depth + 1 < DEPTH;
        const i = ui.interact(at, name, .{
            .role = .menu_item,
            .label = m.label,
            .disabled = m.disabled,
            .focus = if (first == null and m.disabled == null and depth == 0) .tab else .click,
            .checked = m.checked,
            .expanded = if (has) st.open[depth] == k else null,
        });
        if (first == null and i.enabled) first = i.id;
        const open = has and st.open[depth] == k;
        if (i.hover and moving(ui)) {
            // The pointer leads: submenus open and close under it.
            if (i.enabled and !i.focused) ui.setFocus(i.id);
            const want: u8 = if (has and i.enabled) @intCast(k) else 255;
            if (st.open[depth] != want) {
                st.open[depth] = want;
                for (st.open[depth + 1 ..]) |*x| x.* = 255;
                ui.again();
            }
        }
        if (i.focused) {
            if (has and ui.press(i.id, .right)) {
                st.open[depth] = @intCast(k);
                st.enter = depth + 1;
                ui.again();
            }
            const step: isize = if (ui.press(i.id, .down)) 1 else if (ui.press(i.id, .up)) -1 else 0;
            if (step != 0) if (neighbour(items, k, step)) |n| ui.moveFocus(ui.id(ui.print("{d}", .{n})));
            if (ui.press(i.id, .home)) if (neighbour(items, items.len - 1, 1)) |n| ui.moveFocus(ui.id(ui.print("{d}", .{n})));
            if (ui.press(i.id, .end)) if (neighbour(items, 0, -1)) |n| ui.moveFocus(ui.id(ui.print("{d}", .{n})));
        }
        if (i.clicked) {
            if (has) {
                st.open[depth] = @intCast(k);
                if (i.by_key) st.enter = depth + 1;
                ui.again();
            } else picked.* = m.id;
        }
        if (open) sub = .{ .rect = at, .k = @intCast(k) };
        if (!i.visible) continue;
        if (i.enabled and (i.hover or i.focused or open)) {
            ui.ok(ui.list.roundRect(at, 7, t.chosen));
            if (i.ring) ui.ok(ui.list.outline(at, 7, 1.5, t.focus));
        }
        const ink = if (!i.enabled) t.faint else if (m.danger) t.tone(.bad).ink else t.text;
        const quiet = if (!i.enabled) t.faint else if (m.danger) t.tone(.bad).ink else t.muted;
        var row = layout.row(layout.padded(at, t.gap, 0, t.gap, 0), .{ .gap = t.gap });
        if (lead) {
            const spot = row.next(s);
            if (m.checked) |on| {
                if (on) basic.icon(ui, spot, .check, s, t.tone(.accent).ink);
            } else if (m.icon) |which| basic.icon(ui, spot, which, s, quiet);
        }
        if (has) basic.arrow(ui, row.last(s * 0.7), 0, quiet) else if (m.shortcut) |x| {
            ui.ok(ui.list.pushAlpha(if (i.enabled) 1 else 0.5));
            basic.keys(ui, row.last(basic.keysWidth(ui, x)), x);
            ui.ok(ui.list.popAlpha());
        }
        ui.ok(ui.sys.label(ui.list, row.rest(), m.label, t.style(.body), ink, .start));
    }
    if (area) |*a| a.end(h - 8);
    if (st.enter == depth) {
        st.enter = 255;
        if (first) |f| ui.moveFocus(f);
    }
    if (depth > 0 and ui.takeKey(.{}, .left)) {
        // Back to the item that opened this level.
        st.open[depth - 1] = 255;
        ui.moveFocus(ui.parentId());
        return;
    }
    if (sub) |x| {
        ui.push(ui.print("{d}", .{x.k}));
        defer ui.pop();
        level(ui, me, x.rect, .right, items[x.k].items, depth + 1, st, picked);
    }
}

fn moving(ui: *const Ui) bool {
    for (ui.events) |e| if (e == .mouse_move) return true;
    return false;
}

fn neighbour(items: []const MenuItem, k: usize, step: isize) ?usize {
    var at: isize = @intCast(k);
    for (items) |_| {
        at = @mod(at + step, @as(isize, @intCast(items.len)));
        const m = items[@intCast(at)];
        if (!m.separator and m.disabled == null) return @intCast(at);
    }
    return null;
}

// ── Popovers ────────────────────────────────────────────────────────────────

pub const PopoverOptions = struct {
    side: Ui.Side = .below,
    pad: ?f32 = null,
    name: []const u8 = "",
    /// Take the keyboard (off: the focus stays in the field it belongs to).
    trap: bool = true,
};

/// Open the popover or menu `key`, from the widget `anchor` (0: none).
pub fn openPopover(ui: *Ui, key: []const u8, anchor: ui_mod.Id) void {
    ui.openOverlay(ui.id(key), anchor);
}

/// A w x h sheet beside `anchor` while it is open: draw in the rectangle it
/// returns, then call ui.endPopover().
pub fn popover(ui: *Ui, key: []const u8, anchor: Rect, w: f32, h: f32, o: PopoverOptions) ?Rect {
    const me = ui.id(key);
    if (!ui.beginOverlay(me, .{ .trap = o.trap })) return null;
    const pad = o.pad orelse ui.theme.pad;
    const r = ui.place(ui.anchorOf(anchor), w + 2 * pad, h + 2 * pad, o.side);
    _ = ui.popupSheet(me, r);
    ui.push(key);
    ui.describe(r, "", .{ .role = .popover, .label = o.name });
    return r.inset(pad);
}

pub fn endPopover(ui: *Ui) void {
    ui.pop();
    ui.endOverlay();
}

// ── Dialogs and sheets ──────────────────────────────────────────────────────

pub const DialogOptions = struct {
    title: []const u8,
    width: f32 = 480,
    /// Of the whole dialog; at most the window's.
    height: f32 = 320,
    /// Room for a row of buttons at the bottom.
    footer: bool = true,
    /// A click beside it closes it. Off for forms with something to lose.
    outside: bool = true,
};

pub const Dialog = struct {
    ui: *Ui,
    body: Rect,
    /// Take buttons from its end: layout.row(d.footer, .{ .gap = 8 }).last(w).
    footer: Rect,
    me: ui_mod.Id,
    open: *const bool,

    pub fn end(d: *const Dialog) void {
        d.ui.ok(d.ui.list.popClip());
        d.ui.pop();
        d.ui.endOverlay();
        // One of its own buttons closed it: now, not in the next frame. What
        // the page opens there would stand above it, and close with it.
        if (!d.open.*) {
            d.ui.closeOverlay(d.me);
            lastOf(d.ui, d.me).open = false;
        }
    }
};
/// How a dialog's `open` was when it was last asked for.
const Last = struct { open: bool, frame: u32 };
fn lastOf(ui: *Ui, me: ui_mod.Id) *Last {
    return ui.keep(me, "open", Last, .{ .open = false, .frame = ui.frame });
}

/// Whether an overlay that belongs to `open.*` is on: opens it when the
/// application set `open`, clears `open` when the user closed it. Many pages
/// ask only while `open` is set: what was not asked for in the last frame
/// was not open, whatever closed it.
fn follow(ui: *Ui, me: ui_mod.Id, open: *bool) bool {
    const last = lastOf(ui, me);
    const was = last.open and ui.frame -% last.frame <= 1;
    if (open.* and !was) ui.openOverlay(me, 0);
    if (open.* and was and !ui.isOpen(me)) open.* = false;
    if (!open.* and was) ui.closeOverlay(me);
    last.* = .{ .open = open.*, .frame = ui.frame };
    return open.*;
}

/// A dialog while `open.*`; Escape and its close button clear it. Draw into
/// `.body` and `.footer`, then call `.end()`.
pub fn dialog(ui: *Ui, key: []const u8, open: *bool, o: DialogOptions) ?Dialog {
    const me = ui.id(key);
    if (!follow(ui, me, open)) return null;
    if (!ui.beginOverlay(me, .{ .modal = true, .outside = o.outside })) return null;
    const win = ui.window;
    const r0 = layout.center(win, @min(o.width, win.w - 24), @min(o.height, win.h - 24));
    const k = ui.popupProgress(me);
    const r = Rect.init(@round(r0.x), @round(r0.y + 10 * (1 - k)), r0.w, r0.h);
    _ = ui.popupSheet(me, r);
    return frame(ui, key, me, open, r, o, .dialog);
}

pub const SheetOptions = struct {
    title: []const u8,
    width: f32 = 380,
    right: bool = true,
    footer: bool = false,
    /// Dims and blocks the page. Off: both can be used.
    modal: bool = true,
};

/// A panel along the whole side of the window, used like `dialog`.
pub fn sheet(ui: *Ui, key: []const u8, open: *bool, o: SheetOptions) ?Dialog {
    const me = ui.id(key);
    if (!follow(ui, me, open)) return null;
    if (!ui.beginOverlay(me, .{ .modal = o.modal, .trap = o.modal, .outside = o.modal })) return null;
    const win = ui.window;
    const w = @min(o.width, win.w - 32);
    const away = (w + 20) * (1 - ui.popupProgress(me));
    const r = Rect.init(if (o.right) win.right() - w - 8 + away else 8 - away, 8, w, win.h - 16);
    _ = ui.popupSheet(me, r);
    ui.list.alpha = 1;
    return frame(ui, key, me, open, r, .{ .title = o.title, .footer = o.footer }, .sheet);
}

fn frame(ui: *Ui, key: []const u8, me: ui_mod.Id, open: *bool, r: Rect, o: DialogOptions, role: ui_mod.Role) Dialog {
    const t = ui.theme;
    ui.push(key);
    ui.describe(r, "", .{ .role = role, .label = o.title });
    ui.ok(ui.list.pushClip(r));
    const pad = @round(t.pad * 1.35);
    var col = layout.column(layout.padded(r, pad, pad * 0.8, pad, pad), .{});
    var head = layout.row(col.next(t.control), .{ .gap = t.gap });
    const x = head.last(t.control);
    // (drawn first, focused last: the body's first widget gets the keyboard)
    ui.closeAfter(x, me, open);
    basic.label(ui, head.rest(), o.title, .{ .style = .title });
    col.skip(@round(t.pad * 0.6));
    var foot = Rect{};
    if (o.footer) {
        foot = col.last(t.control);
        _ = col.last(@round(t.pad * 0.8));
    }
    return .{ .ui = ui, .body = col.rest(), .footer = foot, .me = me, .open = open };
}

pub const ConfirmOptions = struct {
    title: []const u8,
    text: []const u8,
    action: []const u8 = "OK",
    cancel: []const u8 = "Cancel",
    /// It destroys something: the button is red and Cancel has the keyboard.
    danger: bool = false,
};
pub const Answer = enum { waiting, yes, no };

/// A question while `open.*`. `.yes` and `.no` come once, and close it.
pub fn confirm(ui: *Ui, key: []const u8, open: *bool, o: ConfirmOptions) Answer {
    const was = open.*;
    const t = ui.theme;
    const w = t.options.font_size * 30;
    const pad = @round(t.pad * 1.35);
    const inner = @min(w, ui.window.w - 24) - 2 * pad;
    const text_h = basic.textHeight(ui, o.text, .body, inner);
    const h = pad * 1.8 + 2 * t.control + @round(t.pad * 0.6) + @round(t.pad * 0.8) + text_h + t.gap;
    const d = dialog(ui, key, open, .{ .title = o.title, .width = w, .height = h, .outside = false }) orelse return if (was) .no else .waiting;
    defer d.end();
    _ = basic.paragraph(ui, d.body, o.text, .{ .muted = true });
    var row = layout.row(d.footer, .{ .gap = t.gap });
    const yes = row.last(@max(t.control * 2.4, basic.buttonWidth(ui, o.action, false)));
    const no = row.last(@max(t.control * 2.4, basic.buttonWidth(ui, o.cancel, false)));
    var answer = Answer.waiting;
    if (o.danger) {
        if (basic.button(ui, no, "no", o.cancel, .{})) answer = .no;
        if (basic.button(ui, yes, "yes", o.action, .{ .kind = .danger })) answer = .yes;
    } else {
        if (basic.button(ui, yes, "yes", o.action, .{ .kind = .primary })) answer = .yes;
        if (basic.button(ui, no, "no", o.cancel, .{})) answer = .no;
    }
    if (answer != .waiting) {
        open.* = false;
        ui.again();
    }
    return answer;
}

// ── Toasts ──────────────────────────────────────────────────────────────────

/// Short messages in the corner. Caller-owned; `push` copies the strings.
pub const Toasts = struct {
    items: [MAX]Toast = undefined,
    n: usize = 0,
    serial: u32 = 0,

    pub const MAX = 6;
    pub const TEXT = 240;
    pub const Toast = struct {
        serial: u32,
        tone: themes.Tone,
        text: [TEXT]u8,
        text_len: u16,
        action: [32]u8,
        action_len: u8,
        /// When it came, and when it goes (0: stays until closed).
        since: u64,
        until: u64,
        tag: u32,

        pub fn str(x: *const Toast) []const u8 {
            return x.text[0..x.text_len];
        }
    };

    pub const Options = struct {
        tone: themes.Tone = .neutral,
        /// A button on it; `toasts` returns `tag` when it is pressed.
        action: []const u8 = "",
        tag: u32 = 0,
        /// Milliseconds it stays; 0: until closed. Null: 4 s, errors 10 s.
        ms: ?u32 = null,
    };

    /// Show a message. When all places are taken the oldest goes. Fails when
    /// the text is longer than TEXT bytes: show such a text elsewhere.
    pub fn push(ts: *Toasts, now: u64, s: []const u8, o: Options) error{TooLong}!void {
        if (s.len > TEXT or o.action.len > 32) return error.TooLong;
        if (ts.n == MAX) ts.remove(0);
        const x = &ts.items[ts.n];
        ts.n += 1;
        ts.serial +%= 1;
        const ms = o.ms orelse if (o.tone == .bad) @as(u32, 10_000) else 4_000;
        x.* = .{ .serial = ts.serial, .tone = o.tone, .text = undefined, .text_len = @intCast(s.len), .action = undefined, .action_len = @intCast(o.action.len), .since = now, .until = if (ms == 0) 0 else now + ms, .tag = o.tag };
        @memcpy(x.text[0..s.len], s);
        @memcpy(x.action[0..o.action.len], o.action);
    }

    fn remove(ts: *Toasts, i: usize) void {
        std.mem.copyForwards(Toast, ts.items[i .. ts.n - 1], ts.items[i + 1 .. ts.n]);
        ts.n -= 1;
    }
};

/// Draw the newest toast in the middle of the title bar, where it covers
/// nothing one works with; the others wait behind it, with their time
/// standing still, and it says how many. The tag of one whose button
/// was pressed. Call it last, once a frame. Time stops while the pointer is
/// on one.
pub fn toasts(ui: *Ui, key: []const u8, ts: *Toasts) ?u32 {
    ui.push(key);
    defer ui.pop();
    var i: usize = 0;
    while (i < ts.n) {
        const x = &ts.items[i];
        if (x.until != 0 and ui.now >= x.until) ts.remove(i) else i += 1;
    }
    if (ts.n == 0) return null;
    if (!ui.beginTop()) return null;
    defer ui.endOverlay();
    const t = ui.theme;
    const w = @min(t.options.font_size * 36, ui.window.w - 24);
    var pressed: ?u32 = null;
    var gone: ?usize = null;
    i = ts.n;
    while (i > 0) {
        i -= 1;
        if (i + 1 < ts.n) {
            const x = &ts.items[i];
            if (x.until != 0) x.until = @max(x.until, ui.now + 2500);
            continue;
        }
        var more_buf: [16]u8 = undefined;
        const more: []const u8 = if (i == 0) "" else std.fmt.bufPrint(&more_buf, "+{d}", .{i}) catch "";
        const more_w = if (more.len != 0) @round(t.options.font_size * 1.8) else 0;
        const x = &ts.items[i];
        ui.pushIndex(x.serial);
        defer ui.pop();
        const c = t.tone(x.tone);
        const s = basic.iconSize(ui);
        const close_w = @round(t.control * 0.8);
        const action = x.action[0..x.action_len];
        const action_w = if (action.len > 0) basic.buttonWidth(ui, action, false) else 0;
        const text_w = w - 2 * t.pad - s - t.gap - close_w - more_w - (if (action_w > 0) action_w + t.gap else 0);
        const text_h = basic.textHeight(ui, x.str(), .body, text_w);
        const h = @max(text_h, t.control * 0.8) + t.pad * 0.7;
        const k = ui.progressOf(x.since, 180);
        if (k < 1) ui.again();
        const r = Rect.init(@round((ui.window.w - w) / 2), @round(4 - (1 - k) * 20), w, h);
        ui.catchPointer(r);
        ui.list.alpha = k;
        ui.ok(t.sheet(ui.list, r, t.panel_radius, t.popup, 10));
        ui.ok(ui.list.roundRect(Rect.init(r.x + 5, r.y + 9, 3, r.h - 18), 1.5, c.solid));
        ui.describe(r, "", .{ .role = .toast, .label = x.str() });
        var row = layout.row(layout.padded(r, t.pad, 0, t.pad * 0.5, 0), .{ .gap = t.gap });
        const which: icons.Icon = switch (x.tone) {
            .good => .success,
            .warn => .warning,
            .bad => .@"error",
            else => .info,
        };
        basic.icon(ui, row.next(s), which, s, c.ink);
        if (basic.iconButton(ui, layout.center(row.last(close_w), close_w, close_w), "close", .close, "Close", .{ .keep_focus = true })) gone = i;
        if (more_w > 0) basic.label(ui, row.last(more_w), more, .{ .style = .small });
        if (action.len > 0 and basic.button(ui, layout.center(row.last(action_w), action_w, t.control * 0.85), "action", action, .{ .keep_focus = true })) {
            pressed = x.tag;
            gone = i;
        }
        _ = basic.paragraph(ui, Rect.init(row.rest().x, @round(r.y + (r.h - text_h) / 2), text_w, text_h), x.str(), .{});
        ui.list.alpha = 1;
        if (x.until != 0) {
            if (r.contains(ui.mouse.x, ui.mouse.y) and ui.mouse_in) x.until = @max(x.until, ui.now + 1500);
            ui.wakeAt(x.until);
        }
    }
    if (gone) |g| {
        ts.remove(g);
        ui.again();
    }
    return pressed;
}
