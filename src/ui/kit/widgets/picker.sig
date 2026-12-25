//! Colours, dates and times.

const std = @import("std");
const canvas = @import("../canvas.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const edits = @import("edit.sig");
const sliders = @import("slider.sig");
const overlay = @import("overlay.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const Color = canvas.Color;
const alpha = canvas.withAlpha;

// ── Colour ──────────────────────────────────────────────────────────────────

/// Keep one in your state for each picker.
pub const ColorState = struct {
    /// 0 to 1 each. The hue stays while the colour is grey.
    h: f32 = 0,
    s: f32 = 0,
    v: f32 = 0,
    last: Color = .{ -1, 0, 0, 0 },
    hex: edits.EditBuf(16) = .{},
};

pub fn fromHsv(h: f32, s: f32, v: f32) Color {
    const x = @mod(h, 1) * 6;
    const f = x - @floor(x);
    const p = v * (1 - s);
    const q = v * (1 - s * f);
    const t = v * (1 - s * (1 - f));
    return switch (@as(u8, @intFromFloat(@min(5, @floor(x))))) {
        0 => .{ v, t, p, 1 },
        1 => .{ q, v, p, 1 },
        2 => .{ p, v, t, 1 },
        3 => .{ p, q, v, 1 },
        4 => .{ t, p, v, 1 },
        else => .{ v, p, q, 1 },
    };
}

/// Hue, saturation, value; a grey keeps `hue`.
pub fn toHsv(c: Color, hue: f32) [3]f32 {
    const hi = @max(c[0], @max(c[1], c[2]));
    const lo = @min(c[0], @min(c[1], c[2]));
    const d = hi - lo;
    if (d < 1e-5) return .{ hue, 0, hi };
    const h = if (hi == c[0]) (c[1] - c[2]) / d else if (hi == c[1]) 2 + (c[2] - c[0]) / d else 4 + (c[0] - c[1]) / d;
    return .{ @mod(h / 6, 1), d / hi, hi };
}

fn parseHex(s_: []const u8) ?Color {
    const s = std.mem.trimStart(u8, std.mem.trim(u8, s_, " "), "#");
    if (s.len == 3) {
        const v = std.fmt.parseInt(u24, s, 16) catch return null;
        return canvas.rgb((((v >> 8) & 15) * 0x110000) | (((v >> 4) & 15) * 0x1100) | ((v & 15) * 0x11));
    }
    if (s.len != 6) return null;
    return canvas.rgb(std.fmt.parseInt(u24, s, 16) catch return null);
}

pub const COLOR_W: f32 = 232;
pub const COLOR_H: f32 = 216;

/// A square of saturation and value, a hue strip and the hexadecimal
/// number; about COLOR_W x COLOR_H. For a button that opens it use
/// ui.popover. True when the colour changed. (Alpha stays as it is.)
pub fn colorPicker(ui: *Ui, rect: Rect, key: []const u8, st: *ColorState, value: *Color, o: struct { disabled: ?[]const u8 = null, name: []const u8 = "Colour" }) bool {
    ui.push(key);
    defer ui.pop();
    const t = ui.theme;
    if (!std.meta.eql(st.last, value.*)) {
        const x = toHsv(value.*, st.h);
        st.h = x[0];
        st.s = x[1];
        st.v = x[2];
        st.last = value.*;
    }
    const was = [3]f32{ st.h, st.s, st.v };
    var col = layout.column(rect, .{ .gap = 10 });
    const foot = col.last(t.control);
    const strip = col.last(14);
    const area = col.rest();
    const hex = ui.print("#{X:0>2}{X:0>2}{X:0>2}", .{ byte(value[0]), byte(value[1]), byte(value[2]) });

    const a = ui.interact(area, "area", .{ .role = .picker, .label = ui.print("{s}: strength and brightness", .{o.name}), .value = ui.print("{d:.0}%, {d:.0}%", .{ st.s * 100, st.v * 100 }), .disabled = o.disabled, .activate = false, .cursor = .cross });
    if (a.held) {
        st.s = std.math.clamp((ui.mouse.x - area.x) / @max(1, area.w), 0, 1);
        st.v = 1 - std.math.clamp((ui.mouse.y - area.y) / @max(1, area.h), 0, 1);
    }
    while (ui.press(a.id, .right)) st.s = @min(1, st.s + 0.02);
    while (ui.press(a.id, .left)) st.s = @max(0, st.s - 0.02);
    while (ui.press(a.id, .up)) st.v = @min(1, st.v + 0.02);
    while (ui.press(a.id, .down)) st.v = @max(0, st.v - 0.02);
    const pure = fromHsv(st.h, 1, 1);
    ui.ok(ui.list.gradient(area, 8, .{ 1, 1, 1, 1 }, pure, .right));
    ui.ok(ui.list.gradient(area, 8, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 1 }, .down));
    ui.ok(ui.list.outline(area, 8, 1, t.edge(t.accent, 0.3)));
    if (a.ring) ui.ok(t.focusRing(ui.list, area, 8));
    dot(ui, area.x + area.w * st.s, area.y + area.h * (1 - st.v), fromHsv(st.h, st.s, st.v));

    const h = ui.interact(strip, "hue", .{ .role = .slider, .label = ui.print("{s}: hue", .{o.name}), .value = ui.print("{d:.0}", .{st.h * 360}), .disabled = o.disabled, .activate = false });
    if (h.held) st.h = std.math.clamp((ui.mouse.x - strip.x) / @max(1, strip.w), 0, 0.9999);
    while (ui.press(h.id, .right)) st.h = @min(0.9999, st.h + 1.0 / 120.0);
    while (ui.press(h.id, .left)) st.h = @max(0, st.h - 1.0 / 120.0);
    ui.ok(ui.list.pushRoundClip(strip, 7));
    for (0..6) |k| {
        const f: f32 = @floatFromInt(k);
        ui.ok(ui.list.gradient(Rect.init(strip.x + strip.w * f / 6, strip.y, strip.w / 6 + 0.5, strip.h), 0, fromHsv(f / 6, 1, 1), fromHsv((f + 1) / 6, 1, 1), .right));
    }
    ui.ok(ui.list.popClip());
    if (h.ring) ui.ok(t.focusRing(ui.list, strip, 7));
    dot(ui, strip.x + strip.w * st.h, strip.y + strip.h / 2, pure);
    if (o.disabled != null) ui.ok(ui.list.roundRect(Rect.init(area.x, area.y, area.w, strip.bottom() - area.y), 8, alpha(t.surface, 0.6)));

    var changed = false;
    var row = layout.row(foot, .{ .gap = t.gap });
    const swatch = row.next(foot.h);
    ui.ok(ui.list.roundRect(swatch, t.radius, value.*));
    ui.ok(ui.list.outline(swatch, t.radius, 1, t.edge(t.text, 0.3)));
    ui.push("hex");
    const mine = ui.focus == ui.id("text") or ui.isOpen(ui.id("menu"));
    ui.pop();
    if (!mine) _ = st.hex.set(hex);
    const typed = parseHex(st.hex.text());
    const r = edits.textField(ui, row.rest(), "hex", st.hex.ref(), .{ .name = ui.print("{s}: hexadecimal", .{o.name}), .disabled = o.disabled, .code = true, .select_all = true, .wrong = if (typed == null) "Write it like #9E63FF" else "" });
    if (r.changed) if (parseHex(st.hex.text())) |c| {
        const x = toHsv(c, st.h);
        st.h = x[0];
        st.s = x[1];
        st.v = x[2];
        value.* = .{ c[0], c[1], c[2], value[3] };
        st.last = value.*;
        changed = true;
    };
    if (!changed and !std.meta.eql(was, [3]f32{ st.h, st.s, st.v })) {
        const c = fromHsv(st.h, st.s, st.v);
        value.* = .{ c[0], c[1], c[2], value[3] };
        st.last = value.*;
        changed = true;
    }
    if (changed) ui.again();
    return changed;
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

fn dot(ui: *Ui, x: f32, y: f32, c: Color) void {
    ui.ok(ui.list.circle(x, y, 8, .{ 0, 0, 0, 0.45 }));
    ui.ok(ui.list.circle(x, y, 7, .{ 1, 1, 1, 1 }));
    ui.ok(ui.list.circle(x, y, 5, alpha(c, 1)));
}

// ── Dates ───────────────────────────────────────────────────────────────────

pub const DateTime = struct {
    year: i32,
    /// 1 to 12, 1 to 31.
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,

    pub fn sameDay(a: DateTime, b: DateTime) bool {
        return a.year == b.year and a.month == b.month and a.day == b.day;
    }

    /// Minutes since the start of the year 0 (for comparing).
    pub fn order(d: DateTime) i64 {
        return (dayNumber(d.year, d.month, d.day) * 24 + d.hour) * 60 + d.minute;
    }

    /// `n` days later (earlier when negative).
    pub fn plusDays(d: DateTime, n: i64) DateTime {
        const x = fromDayNumber(dayNumber(d.year, d.month, d.day) + n);
        return .{ .year = x.year, .month = x.month, .day = x.day, .hour = d.hour, .minute = d.minute };
    }

    /// `n` months later, on the same day or the month's last.
    pub fn plusMonths(d: DateTime, n: i32) DateTime {
        const m = d.year * 12 + d.month - 1 + n;
        const year = @divFloor(m, 12);
        const month: u8 = @intCast(@mod(m, 12) + 1);
        return .{ .year = year, .month = month, .day = @min(d.day, daysIn(year, month)), .hour = d.hour, .minute = d.minute };
    }

    /// 0 is Monday.
    pub fn weekday(d: DateTime) u8 {
        return @intCast(@mod(dayNumber(d.year, d.month, d.day) + 2, 7));
    }
};

fn leap(y: i32) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

pub fn daysIn(year: i32, month: u8) u8 {
    return switch (month) {
        2 => if (leap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1 March of the year 0 (years start in March, so that the leap
/// day is the last).
fn dayNumber(year: i32, month: u8, day: u8) i64 {
    const y: i64 = if (month > 2) year else @as(i64, year) - 1;
    const m: i64 = if (month > 2) month - 3 else month + 9;
    return y * 365 + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + day - 1;
}

fn fromDayNumber(n: i64) DateTime {
    var y = @divFloor(10_000 * n + 14_780, 3_652_425);
    var left = n - (365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400));
    if (left < 0) {
        y -= 1;
        left = n - (365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400));
    }
    const m = @divFloor(100 * left + 52, 3060);
    const month = @mod(m + 2, 12) + 1;
    return .{ .year = @intCast(y + @divFloor(m + 2, 12)), .month = @intCast(month), .day = @intCast(left - @divFloor(m * 306 + 5, 10) + 1) };
}

const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const weekdays = [_][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };

pub const DateOptions = struct {
    /// Also hours and minutes.
    time: bool = false,
    /// Marked in the calendar, and what "Today" chooses.
    today: ?DateTime = null,
    min: ?DateTime = null,
    max: ?DateTime = null,
    placeholder: []const u8 = "Choose a date",
    /// 0: weeks start on Monday, 6: on Sunday.
    first_weekday: u8 = 0,
    name: []const u8 = "Date",
    disabled: ?[]const u8 = null,
};

/// A box showing the date, which opens a calendar: arrow keys move by days
/// and weeks, PgUp and PgDn by months. `value.*` null: none chosen. True
/// when it changed.
pub fn datePicker(ui: *Ui, rect: Rect, key: []const u8, value: *?DateTime, o: DateOptions) bool {
    ui.push(key);
    defer ui.pop();
    const t = ui.theme;
    const s: []const u8 = if (value.*) |d| (if (o.time) ui.print("{d} {s} {d}, {d:0>2}:{d:0>2}", .{ d.day, months[d.month - 1][0..3], d.year, d.hour, d.minute }) else ui.print("{d} {s} {d}", .{ d.day, months[d.month - 1][0..3], d.year })) else "";
    const pop = ui.id("calendar");
    const i = ui.interact(rect, "box", .{ .role = .picker, .label = o.name, .value = s, .disabled = o.disabled, .expanded = ui.isOpen(pop) });
    const cur = ui.keep(pop, "cursor", DateTime, .{ .year = 2026, .month = 1, .day = 1 });
    if (i.clicked) {
        if (ui.isOpen(pop)) ui.closeOverlay(pop) else {
            cur.* = value.* orelse o.today orelse cur.*;
            ui.openOverlay(pop, i.id);
        }
    }
    if (i.visible) {
        ui.ok(t.inset(ui.list, rect, t.radius, if (ui.isOpen(pop)) alpha(t.focus, 0.85) else if (i.hover and i.enabled) t.edge(t.accent, 0.8) else t.edge(t.accent, 0.3)));
        var row = layout.row(layout.padded(rect, t.pad * 0.75, 0, t.pad * 0.6, 0), .{ .gap = t.gap });
        const size = basic.iconSize(ui);
        basic.icon(ui, row.last(size), .calendar, size, if (i.enabled) t.muted else t.faint);
        ui.ok(ui.sys.label(ui.list, row.rest(), if (s.len > 0) s else o.placeholder, t.style(.body), if (!i.enabled) t.faint else if (s.len > 0) t.text else t.muted, .start));
        if (i.ring) ui.ok(t.focusRing(ui.list, rect, t.radius));
    }
    const cell = t.control;
    const w = cell * 7;
    const h = cell * 9 + 6 + (if (o.time) cell + 8 else 0);
    const r = overlay.popover(ui, "calendar", rect, w, h, .{ .name = "Calendar" }) orelse return false;
    defer overlay.endPopover(ui);
    const was = value.*;
    var col = layout.column(r, .{});

    var head = layout.row(col.next(cell), .{});
    if (basic.iconButton(ui, head.next(cell), "earlier", .chevron_left, "Month before", .{ .keep_focus = true })) cur.* = cur.plusMonths(-1);
    if (basic.iconButton(ui, head.last(cell), "later", .chevron_right, "Month after", .{ .keep_focus = true })) cur.* = cur.plusMonths(1);
    basic.label(ui, head.rest(), ui.print("{s} {d}", .{ months[cur.month - 1], cur.year }), .{ .style = .strong, .alignment = .center });

    const names = col.next(cell);
    for (0..7) |k| ui.ok(ui.sys.label(ui.list, Rect.init(names.x + cell * @as(f32, @floatFromInt(k)), names.y, cell, cell), weekdays[(k + o.first_weekday) % 7], t.style(.tiny), t.muted, .center));

    // The days are one tab stop.
    const days = col.next(cell * 6);
    const g = ui.interact(days, "days", .{ .role = .picker, .label = "Day", .value = ui.print("{d} {s} {d}", .{ cur.day, months[cur.month - 1], cur.year }) });
    var go = false;
    if (g.focused) {
        while (ui.press(g.id, .left)) cur.* = cur.plusDays(-1);
        while (ui.press(g.id, .right)) cur.* = cur.plusDays(1);
        while (ui.press(g.id, .up)) cur.* = cur.plusDays(-7);
        while (ui.press(g.id, .down)) cur.* = cur.plusDays(7);
        while (ui.press(g.id, .page_up)) cur.* = cur.plusMonths(-1);
        while (ui.press(g.id, .page_down)) cur.* = cur.plusMonths(1);
        go = g.by_key;
    }
    const month = cur.month;
    var first = cur.*;
    first.day = 1;
    first = first.plusDays(-@as(i64, @mod(@as(i32, first.weekday()) - o.first_weekday, 7)));
    for (0..42) |k| {
        const d = first.plusDays(@intCast(k));
        const spot = Rect.init(days.x + cell * @as(f32, @floatFromInt(k % 7)), days.y + cell * @as(f32, @floatFromInt(k / 7)), cell, cell).inset(1.5);
        const free = allowed(d, o);
        const hover = ui.over(spot);
        const chosen = if (value.*) |v| v.sameDay(d) else false;
        ui.describe(spot, ui.print("{d}-{d}", .{ d.month, d.day }), .{ .role = .option, .label = ui.print("{d}", .{d.day}), .selected = chosen, .disabled = if (free) null else "Outside the possible dates" });
        if (g.clicked and !g.by_key and spot.contains(ui.mouse.x, ui.mouse.y)) {
            cur.* = d;
            go = true;
        }
        if (chosen) ui.ok(t.button(ui.list, spot, t.radius, t.fill, .idle)) else if (hover and free) ui.ok(ui.list.roundRect(spot, t.radius, t.press));
        if (o.today) |now| if (now.sameDay(d) and !chosen) ui.ok(ui.list.outline(spot, t.radius, 1, t.accent));
        if (g.focused and cur.sameDay(d)) ui.ok(ui.list.outline(spot, t.radius, 1.5, t.focus));
        ui.ok(ui.sys.label(ui.list, spot, ui.print("{d}", .{d.day}), t.style(if (chosen) .strong else .body), if (chosen) t.on_fill else if (!free) t.faint else if (d.month == month) t.text else t.muted, .center));
    }
    if (go and allowed(cur.*, o)) {
        const old = value.* orelse DateTime{ .year = 0, .month = 1, .day = 1, .hour = if (o.today) |n| n.hour else 12, .minute = 0 };
        value.* = .{ .year = cur.year, .month = cur.month, .day = cur.day, .hour = old.hour, .minute = old.minute };
        if (!o.time) ui.closeOverlay(pop);
    }
    if (o.time) {
        col.skip(8);
        var row = layout.row(col.next(cell), .{ .gap = 6 });
        const off: ?[]const u8 = if (value.* == null) "Choose the day first" else null;
        basic.icon(ui, row.next(basic.iconSize(ui)), .clock, 0, t.muted);
        var hour: f64 = if (value.*) |v| @floatFromInt(v.hour) else 0;
        var minute: f64 = if (value.*) |v| @floatFromInt(v.minute) else 0;
        const wide = @round(t.options.font_size * 3.6);
        const a = sliders.numberField(ui, row.next(wide), "hour", "hour", &hour, .{ .max = 23, .step = 1, .disabled = off });
        ui.ok(ui.sys.label(ui.list, row.next(@round(t.options.font_size * 0.6)), ":", t.style(.strong), t.text, .center));
        const b = sliders.numberField(ui, row.next(wide), "minute", "minute", &minute, .{ .max = 59, .step = 1, .disabled = off });
        if ((a or b) and value.* != null) {
            value.*.?.hour = @intFromFloat(hour);
            value.*.?.minute = @intFromFloat(minute);
        }
    }
    col.skip(6);
    var foot = layout.row(col.next(cell), .{ .gap = 6 });
    if (o.today) |now| if (basic.button(ui, foot.next(basic.buttonWidth(ui, "Today", false)), "today", "Today", .{ .kind = .quiet, .disabled = if (allowed(now, o)) null else "Outside the possible dates" })) {
        cur.* = now;
        value.* = now;
        if (!o.time) ui.closeOverlay(pop);
    };
    if (basic.button(ui, foot.last(basic.buttonWidth(ui, "Clear", false)), "clear", "Clear", .{ .kind = .quiet, .disabled = if (value.* == null) "No date is chosen" else null })) {
        value.* = null;
        ui.closeOverlay(pop);
    }
    if (std.meta.eql(was, value.*)) return false;
    ui.again();
    return true;
}

fn allowed(d: DateTime, o: DateOptions) bool {
    const n = dayNumber(d.year, d.month, d.day);
    if (o.min) |m| if (n < dayNumber(m.year, m.month, m.day)) return false;
    if (o.max) |m| if (n > dayNumber(m.year, m.month, m.day)) return false;
    return true;
}

test "dates: every day of 800 years follows the one before" {
    var d = DateTime{ .year = 1600, .month = 1, .day = 1 };
    try std.testing.expectEqual(@as(u8, 5), d.weekday());
    while (d.year < 2400) {
        const n = d.plusDays(1);
        const last = d.day == daysIn(d.year, d.month);
        try std.testing.expectEqual(if (last) 1 else d.day + 1, n.day);
        try std.testing.expectEqual((d.weekday() + 1) % 7, n.weekday());
        try std.testing.expect(n.order() > d.order());
        d = n;
    }
    try std.testing.expectEqual(@as(u8, 4), (DateTime{ .year = 2026, .month = 12, .day = 25 }).weekday());
    const e = (DateTime{ .year = 2024, .month = 1, .day = 31 }).plusMonths(1);
    try std.testing.expectEqual(@as(u8, 29), e.day);
    try std.testing.expectEqual(@as(u8, 12), (DateTime{ .year = 2024, .month = 1, .day = 31 }).plusMonths(-1).month);
}

test "colours go to hue, saturation, value and back" {
    for (0..512) |i| {
        const c = Color{ @as(f32, @floatFromInt(i & 7)) / 7, @as(f32, @floatFromInt((i >> 3) & 7)) / 7, @as(f32, @floatFromInt(i >> 6)) / 7, 1 };
        const x = toHsv(c, 0.3);
        const d = fromHsv(x[0], x[1], x[2]);
        for (c, d) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-4);
    }
    try std.testing.expectEqual(canvas.rgb(0xAABBCC), parseHex("#abc").?);
    try std.testing.expectEqual(canvas.rgb(0x12AB9F), parseHex(" 12ab9f").?);
    try std.testing.expect(parseHex("#12") == null and parseHex("zzzzzz") == null);
}
