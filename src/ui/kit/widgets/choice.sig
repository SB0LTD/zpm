//! Choosing from a list that opens: select, combobox (with search), and
//! multi-select chips.

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const edits = @import("edit.sig");
const scrolls = @import("scroll.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const Choice = basic.Choice;
const alpha = canvas.withAlpha;

pub const SelectOptions = struct {
    placeholder: []const u8 = "Choose",
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
    name: []const u8 = "",
    /// Rows shown before the list scrolls.
    rows: usize = 9,
    /// Shown instead of an empty list.
    empty: []const u8 = "Nothing to choose from",
    /// Combobox: any text will do; read it from `combo.query`.
    free: bool = false,
};

/// Everything for one combobox or multi-select; keep it in your state.
pub const Combo = struct {
    query: edits.EditBuf(256) = .{},
    /// The query was typed (it is not just the chosen label).
    typed: bool = false,
    at: usize = 0,
    list: scrolls.ScrollState = .{},
};

/// A box showing the chosen entry, which opens the list. `value.*` beyond
/// the choices shows the placeholder. True when the value changed. Typing
/// goes to the entry that starts with what was typed.
pub fn select(ui: *Ui, rect: Rect, key: []const u8, choices: []const Choice, value: *usize, o: SelectOptions) bool {
    ui.push(key);
    defer ui.pop();
    const t = ui.theme;
    const pop = ui.id("pop");
    const any = value.* < choices.len;
    const open = ui.isOpen(pop);
    const i = ui.interact(rect, "box", .{
        .role = .select,
        .label = if (o.name.len > 0) o.name else o.placeholder,
        .value = if (any) choices[value.*].label else "",
        .disabled = o.disabled,
        .tip = o.tip,
        .expanded = open,
    });
    const at = ui.keep(pop, "at", usize, 0);
    if (i.clicked or (i.focused and (ui.press(i.id, .down) or ui.press(i.id, .up)))) {
        if (open) ui.closeOverlay(pop) else {
            at.* = if (any) value.* else 0;
            ui.openOverlay(pop, i.id);
            ui.keep(pop, "list", scrolls.ScrollState, .{}).jump(@as(f64, @floatFromInt(at.* -| 3)) * t.row);
        }
    }
    if (i.visible) {
        const radius = t.radius;
        ui.ok(t.inset(ui.list, rect, radius, if (open) alpha(t.focus, 0.85) else if (i.hover and i.enabled) t.edge(t.accent, 0.8) else t.edge(t.accent, 0.3)));
        var row = layout.row(layout.padded(rect, t.pad * 0.75, 0, t.pad * 0.5, 0), .{ .gap = t.gap });
        const s = basic.iconSize(ui);
        basic.icon(ui, row.last(s), .chevrons, s * 0.9, if (i.enabled) t.muted else t.faint);
        if (any) basic.rowText(ui, &row, choices[value.*].label, choices[value.*].icon, "", i.enabled, false) else ui.ok(ui.sys.label(ui.list, row.rest(), o.placeholder, t.style(.body), if (i.enabled) t.muted else t.faint, .start));
        if (i.ring) ui.ok(t.focusRing(ui.list, rect, radius));
    }
    if (!ui.beginOverlay(pop, .{})) return false;
    defer ui.endOverlay();
    const rows: f32 = @floatFromInt(std.math.clamp(choices.len, 1, o.rows));
    var w = rect.w;
    for (choices[0..@min(choices.len, 200)]) |c| w = @max(w, basic.textWidth(ui, c.label, .body) + basic.textWidth(ui, c.detail, .small) + 4 * t.pad + 2 * basic.iconSize(ui));
    const r = ui.place(rect, @min(w, @max(rect.w, t.options.font_size * 32)), rows * t.row + 10, .below);
    _ = ui.popupSheet(pop, r);
    if (choices.len == 0) {
        basic.label(ui, r.inset(5), o.empty, .{ .muted = true, .alignment = .center });
        return false;
    }
    var l = scrolls.virtualList(ui, r.inset(5), "options", .{ .count = choices.len, .row = t.row, .current = at, .name = o.name, .state = ui.keep(pop, "list", scrolls.ScrollState, .{}) });
    const li = l.inter.?;
    if (li.focused) typeAhead(ui, pop, &l, choices, at);
    while (l.next()) |row| option(ui, row, choices[row.index], row.index == value.*, null);
    const go = l.activated != null or li.clicked or (li.focused and ui.press(li.id, .space));
    l.end();
    if (!go or choices[at.*].disabled != null) return false;
    ui.closeOverlay(pop);
    if (value.* == at.*) return false;
    value.* = at.*;
    ui.again();
    return true;
}

/// What was typed into an open list, for as long as the letters follow each
/// other within a second.
const Typed = struct { text: [48]u8 = undefined, len: usize = 0, at: u64 = 0 };
/// "heb" finds Hebrew; one letter, or the same again, goes on to the next
/// entry that starts with it.
fn typeAhead(ui: *Ui, pop: ui_mod.Id, l: *scrolls.List, choices: []const Choice, at: *usize) void {
    const st = ui.keep(pop, "typed", Typed, .{});
    for (ui.events, 0..) |e, k| {
        if (ui.used[k] or e != .text) continue;
        ui.used[k] = true;
        if (ui.now -| st.at > 1000) st.len = 0;
        st.at = ui.now;
        if (e.text.len == 0 or st.len + e.text.len > st.text.len) continue;
        @memcpy(st.text[st.len..][0..e.text.len], e.text);
        st.len += e.text.len;
        const all = st.text[0..st.len];
        // (letters of several bytes are compared whole)
        const one = std.unicode.utf8ByteSequenceLength(all[0]) catch 1;
        const same = all.len % one == 0 and std.ascii.eqlIgnoreCase(all[0 .. all.len - one], all[one..]);
        const part = if (same) all[0..one] else all;
        for (@intFromBool(same)..choices.len + 1) |d| {
            const n = (at.* + d) % choices.len;
            if (!std.ascii.startsWithIgnoreCase(choices[n].label, part)) continue;
            at.* = n;
            l.show(n);
            ui.again();
            break;
        }
    }
}

/// One row of an open list; `checked`: with a checkbox.
fn option(ui: *Ui, row: scrolls.Row, c: Choice, chosen: bool, checked: ?bool) void {
    const t = ui.theme;
    ui.describe(row.rect, ui.print("{d}", .{row.index}), .{ .role = .option, .label = c.label, .value = c.detail, .disabled = c.disabled, .selected = chosen, .checked = checked });
    const hover = ui.over(row.rect);
    const on = c.disabled == null;
    if (row.current) ui.ok(ui.list.roundRect(row.rect, 7, t.chosen)) else if (hover and on) ui.ok(ui.list.roundRect(row.rect, 7, t.hover));
    var line = layout.row(layout.padded(row.rect, t.gap, 0, t.gap, 0), .{ .gap = t.gap });
    const s = basic.iconSize(ui);
    if (checked) |yes| {
        const b = @round(t.options.font_size * 1.15);
        basic.checkMark(ui, layout.center(line.next(s), b, b), yes, false, .{ .enabled = on });
    } else {
        const spot = line.last(s);
        if (chosen) basic.icon(ui, spot, .check, s, t.tone(.accent).ink);
    }
    basic.rowText(ui, &line, c.label, c.icon, c.disabled orelse c.detail, on, chosen);
}

fn has(s: []const u8, part: []const u8) bool {
    var i: usize = 0;
    while (i + part.len <= s.len) : (i += 1) if (std.ascii.eqlIgnoreCase(s[i..][0..part.len], part)) return true;
    return false;
}

fn matches(c: Choice, query: []const u8) bool {
    if (query.len == 0) return true;
    // Every word somewhere in the label or the detail.
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |w| {
        if (!has(c.label, w) and !has(c.detail, w)) return false;
    }
    return true;
}

/// The open list under a field, filtered by `query`. The field keeps the
/// keyboard; its keys were read by `steer`.
fn results(ui: *Ui, pop: ui_mod.Id, anchor: Rect, st: *Combo, choices: []const Choice, query: []const u8, value: ?usize, set: ?[]const bool, enter: bool, o: SelectOptions) ?usize {
    if (!ui.beginOverlay(pop, .{ .trap = false })) return null;
    defer ui.endOverlay();
    const t = ui.theme;
    var n: usize = 0;
    for (choices) |c| n += @intFromBool(matches(c, query));
    const rows: f32 = @floatFromInt(std.math.clamp(n, 1, o.rows));
    const r = ui.place(anchor, anchor.w, rows * t.row + 10, .below);
    _ = ui.popupSheet(pop, r);
    if (n == 0) {
        basic.label(ui, r.inset(5), if (query.len > 0) ui.print("Nothing matches \u{201C}{s}\u{201D}", .{query}) else o.empty, .{ .muted = true, .alignment = .center });
        return null;
    }
    st.at = @min(st.at, n - 1);
    var l = scrolls.virtualList(ui, r.inset(5), "options", .{ .count = n, .row = t.row, .current = &st.at, .name = o.name, .state = &st.list, .keep_focus = true });
    const click = l.inter.?.clicked;
    const shown = ui.keep(pop, "shown", usize, std.math.maxInt(usize));
    if (shown.* != st.at) {
        shown.* = st.at;
        l.show(st.at);
    }
    // Rows come in order: walk the choices along with them.
    var k: usize = 0;
    var seen: usize = 0;
    var picked: ?usize = null;
    for (choices, 0..) |c, i| {
        if (!matches(c, query)) continue;
        if (seen == st.at and (enter or click)) picked = i;
        seen += 1;
        if (seen > st.at) break;
    }
    seen = 0;
    while (l.next()) |row| {
        while (k < choices.len) : (k += 1) {
            if (!matches(choices[k], query)) continue;
            seen += 1;
            if (seen > row.index) break;
        }
        if (k >= choices.len) break;
        option(ui, row, choices[k], if (value) |v| v == k else false, if (set) |s| s[k] else null);
        k += 1;
    }
    l.end();
    if (picked) |p| if (choices[p].disabled != null) return null;
    return picked;
}

/// Up, Down and Enter of the field `me` move in the list; whether Enter was
/// pressed on an entry.
fn steer(ui: *Ui, me: ui_mod.Id, pop: ui_mod.Id, st: *Combo) bool {
    const open = ui.isOpen(pop);
    while (ui.press(me, .down)) {
        if (!open) ui.openOverlay(pop, me) else st.at += 1;
    }
    if (!open) return false;
    while (ui.press(me, .up)) st.at -|= 1;
    while (ui.press(me, .page_down)) st.at += 8;
    while (ui.press(me, .page_up)) st.at -|= 8;
    return ui.press(me, .enter) or ui.press(me, .pad_enter);
}

/// Escape in the field of a list closes the list, and what was typed goes. It
/// is used up only when there was something to leave.
fn leave(ui: *Ui, me: ui_mod.Id, pop: ui_mod.Id, typed: bool) bool {
    const open = ui.isOpen(pop);
    if (!(open or typed) or !ui.press(me, .escape)) return false;
    if (open) ui.closeOverlay(pop);
    return true;
}

/// A text field that searches `choices` as you type. `value.*` is the chosen
/// entry or null. True when it changed (with `free`: or the text did).
pub fn combobox(ui: *Ui, rect: Rect, key: []const u8, st: *Combo, choices: []const Choice, value: *?usize, o: SelectOptions) bool {
    ui.push(key);
    defer ui.pop();
    const pop = ui.id("pop");
    ui.push("field");
    const me = ui.id("text");
    ui.pop();
    if (value.*) |v| if (v >= choices.len) {
        value.* = null;
    };
    const chosen: []const u8 = if (value.*) |v| choices[v].label else "";
    const back = leave(ui, me, pop, st.typed and !o.free);
    if ((ui.focus != me or back) and !o.free) {
        // What was typed and not chosen goes.
        if (st.typed or !std.mem.eql(u8, st.query.text(), chosen)) {
            if (!st.query.set(chosen)) ui.fail(error.ElementsFull);
            st.typed = false;
        }
    }
    const enter = steer(ui, me, pop, st);
    const s = basic.iconSize(ui);
    const r = edits.textField(ui, rect, "field", st.query.ref(), .{ .role = .combobox, .placeholder = o.placeholder, .name = o.name, .disabled = o.disabled, .tip = o.tip, .select_all = true, .clear = value.* != null or st.typed, .expanded = ui.isOpen(pop) });
    if (!(o.disabled == null and st.query.st.len > 0 and (value.* != null or st.typed)))
        basic.icon(ui, Rect.init(rect.right() - s - 8, rect.y, s, rect.h), .chevron_down, s * 0.85, if (o.disabled == null) ui.theme.muted else ui.theme.faint);
    var changed = false;
    if (r.changed) {
        st.typed = true;
        st.at = 0;
        ui.openOverlay(pop, me);
        if (o.free) {
            changed = true;
            value.* = null;
        } else if (st.query.st.len == 0 and value.* != null) {
            value.* = null;
            changed = true;
        }
    }
    if (ui.pressed == me) ui.openOverlay(pop, me);
    if (r.left) ui.closeOverlay(pop);
    const query: []const u8 = if (st.typed) st.query.text() else "";
    if (results(ui, pop, rect, st, choices, query, value.*, null, enter, o)) |p| {
        changed = changed or value.* != p;
        value.* = p;
        if (!st.query.set(choices[p].label)) ui.fail(error.ElementsFull);
        st.typed = false;
        ui.closeOverlay(pop);
    }
    return changed;
}

/// Several of `choices`, as chips that can be taken off, with a field to
/// search for more. `set[i]` says whether choice i is on. Make the
/// rectangle multiSelectHeight high. True when the set changed.
pub fn multiSelect(ui: *Ui, rect: Rect, key: []const u8, st: *Combo, choices: []const Choice, set: []bool, o: SelectOptions) bool {
    std.debug.assert(set.len == choices.len);
    ui.push(key);
    defer ui.pop();
    const t = ui.theme;
    const pop = ui.id("pop");
    ui.push("field");
    const me = ui.id("text");
    ui.pop();
    const focused = ui.focus == me;
    ui.ok(t.inset(ui.list, rect, t.radius, if (focused) alpha(t.focus, 0.85) else t.edge(t.accent, 0.3)));
    var changed = false;
    var flow = chipFlow(ui, rect);
    var last: ?usize = null;
    for (choices, set, 0..) |c, *on, k| {
        if (!on.*) continue;
        last = k;
        if (chip(ui, flow.next(chipWidth(ui, c)), ui.print("chip-{d}", .{k}), c, o.disabled)) {
            on.* = false;
            changed = true;
        }
    }
    if (leave(ui, me, pop, st.query.st.len > 0)) st.query.clear();
    const need = fieldWidth(ui);
    if (flow.area.w - flow.x < need) {
        flow.x = 0;
        flow.y += flow.line_h + flow.gap;
    }
    const line = Rect.init(flow.area.x + flow.x, flow.area.y + flow.y, @max(need, flow.area.w - flow.x), flow.line_h);
    if (focused and st.query.st.len == 0 and ui.press(me, .backspace)) if (last) |k| {
        set[k] = false;
        changed = true;
    };
    const enter = steer(ui, me, pop, st);
    const r = edits.textField(ui, line, "field", st.query.ref(), .{ .role = .combobox, .bare = true, .placeholder = if (last == null) o.placeholder else "", .name = o.name, .disabled = o.disabled, .expanded = ui.isOpen(pop) });
    if (r.changed) st.at = 0;
    if (r.changed or ui.pressed == me) ui.openOverlay(pop, me);
    if (r.left) {
        ui.closeOverlay(pop);
        st.query.clear();
    }
    if (results(ui, pop, rect, st, choices, st.query.text(), null, set, enter, o)) |p| {
        set[p] = !set[p];
        changed = true;
        if (st.query.st.len > 0) st.query.clear();
    }
    if (changed) ui.again();
    return changed;
}

fn fieldWidth(ui: *const Ui) f32 {
    return ui.theme.options.font_size * 7;
}

fn chipFlow(ui: *Ui, rect: Rect) layout.Wrap {
    const h = @round(ui.theme.options.font_size * 1.75);
    const pad = @round((ui.theme.control - h) / 2);
    return layout.wrap(rect.inset(pad), h, 5);
}

fn chipWidth(ui: *Ui, c: Choice) f32 {
    return basic.textWidth(ui, c.label, .small) + ui.theme.options.font_size * 2.7;
}

pub fn multiSelectHeight(ui: *Ui, width: f32, choices: []const Choice, set: []const bool) f32 {
    var flow = chipFlow(ui, Rect.init(0, 0, width, 1e6));
    for (choices, set) |c, on| {
        if (on) _ = flow.next(chipWidth(ui, c));
    }
    if (flow.area.w - flow.x < fieldWidth(ui)) flow.y += flow.line_h + flow.gap;
    return flow.y + flow.line_h + 2 * flow.area.y;
}

/// A chip with a cross; true when the cross was pressed.
fn chip(ui: *Ui, r: Rect, key: []const u8, c: Choice, disabled: ?[]const u8) bool {
    const t = ui.theme;
    const tone = t.tone(.accent);
    ui.ok(ui.list.roundRect(r, r.h / 2, tone.fill));
    ui.ok(ui.list.outline(r, r.h / 2, 1, tone.line));
    var row = layout.row(layout.padded(r, r.h * 0.4, 0, 3, 0), .{ .gap = 2 });
    const x = row.last(r.h * 0.8);
    ui.ok(ui.sys.label(ui.list, row.rest(), c.label, t.style(.small), tone.on_fill, .start));
    const i = ui.interact(x, key, .{ .role = .button, .label = ui.print("Remove {s}", .{c.label}), .disabled = disabled, .focus = .stop });
    basic.icon(ui, x, .close, r.h * 0.55, if (i.hover) t.text else tone.on_fill);
    if (i.ring) ui.ok(ui.list.outline(r, r.h / 2, 1.5, t.focus));
    return i.clicked;
}
