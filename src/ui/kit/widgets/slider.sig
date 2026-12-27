//! Numbers: a slider with its number to type, a stepper, a number field.

const std = @import("std");
const canvas = @import("../canvas.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");
const edits = @import("edit.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;
const alpha = canvas.withAlpha;

pub const NumberOptions = struct {
    min: f64 = 0,
    max: f64 = 1,
    /// Values are whole steps from `min` (0: any value).
    step: f64 = 0,
    /// Digits after the point.
    decimals: u8 = 0,
    /// Shown behind the number: "ms", " GB".
    suffix: []const u8 = "",
    /// What a double click on the slider goes back to.
    usual: ?f64 = null,
    disabled: ?[]const u8 = null,
    tip: []const u8 = "",
    /// Slider: with a number to type at its end.
    number: bool = true,
    /// Slider: small values get more room (context lengths, learning rates).
    log: bool = false,
};

fn settle(v: f64, o: NumberOptions) f64 {
    var x = std.math.clamp(v, o.min, o.max);
    if (o.step > 0) x = std.math.clamp(o.min + @round((x - o.min) / o.step) * o.step, o.min, o.max);
    // Without the tails of binary fractions: 0.7, not 0.7000000000000001.
    const k = std.math.pow(f64, 10, @floatFromInt(o.decimals));
    return if (o.step > 0 or o.decimals > 0) @round(x * k) / k else x;
}

fn format(ui: *Ui, v: f64, o: NumberOptions) []const u8 {
    return switch (o.decimals) {
        0 => ui.print("{d:.0}", .{v}),
        1 => ui.print("{d:.1}", .{v}),
        2 => ui.print("{d:.2}", .{v}),
        3 => ui.print("{d:.3}", .{v}),
        4 => ui.print("{d:.4}", .{v}),
        5 => ui.print("{d:.5}", .{v}),
        6 => ui.print("{d:.6}", .{v}),
        // Learning rates: 0.000200, but 0.00000025 as it is. A shortened text
        // would be taken for the number when Enter is pressed.
        else => long: {
            const s = ui.print("{d:.8}", .{v});
            break :long s[0 .. s.len - (if (std.mem.endsWith(u8, s, "00")) @as(usize, 2) else @intFromBool(std.mem.endsWith(u8, s, "0")))];
        },
    };
}

/// A track with a handle; the arrow keys move it a step, PgUp and PgDn ten.
/// True when the value changed. `name` is its label for screen readers.
pub fn slider(ui: *Ui, rect: Rect, key: []const u8, name: []const u8, value: *f64, o: NumberOptions) bool {
    const t = ui.theme;
    ui.push(key);
    defer ui.pop();
    const was = value.*;
    var row = layout.row(rect, .{ .gap = t.gap });
    if (o.number) {
        const w = @max(basic.textWidth(ui, format(ui, o.max, o), .body), basic.textWidth(ui, format(ui, o.min, o), .body)) + basic.textWidth(ui, o.suffix, .small) + t.pad * 1.5 + 8;
        const h = @min(rect.h, t.control);
        _ = numberField(ui, layout.center(row.last(@min(w, rect.w * 0.5)), 1e6, h), "number", name, value, o);
    }
    const track = row.rest();
    const i = ui.interact(track, "track", .{
        .role = .slider,
        .label = name,
        .value = ui.print("{s}{s}", .{ format(ui, value.*, o), o.suffix }),
        .disabled = o.disabled,
        .tip = o.tip,
        .activate = false,
    });
    const s = @round(t.options.font_size * 1.1);
    const x0 = track.x + s / 2;
    const long = @max(1, track.w - s);
    if (i.held) {
        const k = std.math.clamp((ui.mouse.x - x0) / long, 0, 1);
        value.* = settle(valueAt(k, o), o);
    }
    if (i.pressed and i.clicks == 2) if (o.usual) |u| {
        value.* = settle(u, o);
        ui.active = 0;
    };
    const step = if (o.step > 0) o.step else (o.max - o.min) / 100;
    while (ui.press(i.id, .right) or ui.press(i.id, .up)) value.* = settle(value.* + step, o);
    while (ui.press(i.id, .left) or ui.press(i.id, .down)) value.* = settle(value.* - step, o);
    while (ui.press(i.id, .page_up)) value.* = settle(value.* + step * 10, o);
    while (ui.press(i.id, .page_down)) value.* = settle(value.* - step * 10, o);
    if (ui.press(i.id, .home)) value.* = o.min;
    if (ui.press(i.id, .end)) value.* = o.max;
    if (value.* != was) ui.again();
    if (!i.visible) return value.* != was;

    const k = std.math.clamp(placeOf(value.*, o), 0, 1);
    const bar = Rect.init(track.x, @round(track.y + track.h / 2 - 2.5), track.w, 5);
    ui.ok(t.inset(ui.list, bar, 2.5, t.edge(t.accent, 0.2)));
    const fill = Rect.init(bar.x, bar.y, s / 2 + long * k, bar.h);
    ui.ok(ui.list.gradient(fill, 2.5, if (i.enabled) t.accent else t.faint, if (i.enabled) t.accent2 else t.faint, .right));
    if (o.usual) |u| {
        const ux = x0 + long * std.math.clamp(placeOf(u, o), 0, 1);
        ui.ok(ui.list.rect(Rect.init(ux - 0.5, bar.y - 4, 1, bar.h + 8), alpha(t.muted, 0.6)));
    }
    const cx = x0 + long * k;
    const cy = bar.y + 2.5;
    const grow = ui.ease(i.id, "grow", if (i.enabled and (i.hover or i.held)) 1 else 0, 110);
    const knob = Rect.init(cx - s / 2, cy - s / 2, s, s).inset(1 - grow);
    ui.ok(ui.list.shadow(knob, s / 2, 4, 0, 1, t.shadow));
    ui.ok(ui.list.roundRect(knob, s / 2, if (!i.enabled) t.faint else if (t.options.mode == .light) .{ 1, 1, 1, 1 } else canvas.mix(t.text, t.accent, 0.12)));
    ui.ok(ui.list.outline(knob, s / 2, 1, if (i.enabled) t.accent else t.stroke));
    if (i.ring) ui.ok(t.focusRing(ui.list, knob, s / 2));
    return value.* != was;
}

fn placeOf(v: f64, o: NumberOptions) f32 {
    if (o.max <= o.min) return 0;
    if (o.log and o.min > 0) return @floatCast(@log(@max(v, o.min) / o.min) / @log(o.max / o.min));
    return @floatCast((v - o.min) / (o.max - o.min));
}

fn valueAt(k: f64, o: NumberOptions) f64 {
    if (o.log and o.min > 0) return o.min * std.math.pow(f64, o.max / o.min, k);
    return o.min + (o.max - o.min) * k;
}

/// A number to type. The value follows while what is typed is a number in
/// the range; anything else is marked, and forgotten on leaving the field.
pub fn numberField(ui: *Ui, rect: Rect, key: []const u8, name: []const u8, value: *f64, o: NumberOptions) bool {
    ui.push(key);
    const me = ui.id("text");
    const mine = ui.focus == me or ui.isOpen(ui.id("menu"));
    ui.pop();
    const was = value.*;
    if (mine and ui.number_id != me) {
        _ = ui.number.set(format(ui, value.*, o));
        ui.number_id = me;
    } else if (!mine and ui.number_id == me) ui.number_id = 0;
    if (!mine) _ = ui.number_idle.set(format(ui, value.*, o));
    const buf = if (mine) &ui.number else &ui.number_idle;
    var wrong: []const u8 = "";
    if (mine) {
        if (read(buf.text())) |v| {
            if (v < o.min or v > o.max) wrong = ui.print("From {s} to {s}", .{ format(ui, o.min, o), format(ui, o.max, o) });
        } else wrong = "This is not a number";
    }
    const tail = if (o.suffix.len > 0) basic.textWidth(ui, o.suffix, .small) + 6 else 0;
    // Up and Down step the number.
    var stepped = false;
    if (mine) {
        const step = if (o.step > 0) o.step else (o.max - o.min) / 100;
        while (ui.press(me, .up)) {
            value.* = settle(value.* + step, o);
            stepped = true;
        }
        while (ui.press(me, .down)) {
            value.* = settle(value.* - step, o);
            stepped = true;
        }
    }
    const r = edits.textField(ui, rect, key, buf.ref(), .{ .name = name, .disabled = o.disabled, .tip = o.tip, .select_all = true, .wrong = wrong });
    // Enter takes a number out of the range to the nearest end of it.
    if (r.submitted) if (read(buf.text())) |v| {
        value.* = settle(v, o);
    };
    if (stepped or r.submitted) {
        _ = ui.number.set(format(ui, value.*, o));
        ui.number.st.anchor = 0;
        ui.again();
    } else if (mine and r.changed) {
        if (read(buf.text())) |v| if (v >= o.min and v <= o.max) {
            value.* = settle(v, o);
        };
    }
    if (tail > 0 and !mine) ui.ok(ui.sys.label(ui.list, Rect.init(rect.right() - tail - 5, rect.y, tail, rect.h), o.suffix, ui.theme.style(.small), ui.theme.muted, .right));
    return value.* != was;
}

/// A number, with "," for the point as some keyboards have it.
fn read(s_: []const u8) ?f64 {
    var buf: [48]u8 = undefined;
    const s = std.mem.trim(u8, s_, " ");
    if (s.len == 0 or s.len > buf.len) return null;
    for (s, 0..) |c, i| {
        if (!std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, "+-.,eE", c) == null) return null;
        buf[i] = if (c == ',') '.' else c;
    }
    const v = std.fmt.parseFloat(f64, buf[0..s.len]) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

/// A number between - and +; holding a button keeps counting.
pub fn stepper(ui: *Ui, rect: Rect, key: []const u8, name: []const u8, value: *f64, o: NumberOptions) bool {
    ui.push(key);
    defer ui.pop();
    const was = value.*;
    const step = if (o.step > 0) o.step else 1;
    var row = layout.row(rect, .{ .gap = 3 });
    const w = @min(rect.h, rect.w / 3);
    const less = row.next(w);
    const more = row.last(w);
    if (hold(ui, less, "less", .minus, ui.print("Less {s}", .{name}), o.disabled orelse if (value.* <= o.min) "This is the smallest value" else null)) value.* = settle(value.* - step, o);
    _ = numberField(ui, row.rest(), "number", name, value, o);
    if (hold(ui, more, "more", .plus, ui.print("More {s}", .{name}), o.disabled orelse if (value.* >= o.max) "This is the largest value" else null)) value.* = settle(value.* + step, o);
    if (value.* == was) return false;
    if (ui.number_id != 0) _ = ui.number.set(format(ui, value.*, o));
    ui.again();
    return true;
}

fn hold(ui: *Ui, r: Rect, key: []const u8, which: @import("icons.sig").Icon, name: []const u8, disabled: ?[]const u8) bool {
    const i = basic.press(ui, r, key, name, .{ .icon = which, .disabled = disabled, .kind = .normal, .keep_focus = true }, true);
    const due = ui.keep(i.id, "due", u64, 0);
    if (i.pressed) {
        due.* = ui.now + 400;
        ui.wakeAt(due.*);
        return true;
    }
    if (i.held and i.hover) {
        if (ui.now < due.*) {
            ui.wakeAt(due.*);
            return false;
        }
        due.* = ui.now + 60;
        ui.wakeAt(due.*);
        return true;
    }
    return i.by_key;
}

test "numbers settle on their steps and read back" {
    const o = NumberOptions{ .min = 0, .max = 2, .step = 0.05, .decimals = 2 };
    try std.testing.expectEqual(@as(f64, 0.7), settle(0.7000000001, o));
    try std.testing.expectEqual(@as(f64, 0.35), settle(0.33, o));
    try std.testing.expectEqual(@as(f64, 2), settle(9, o));
    try std.testing.expectEqual(@as(?f64, 1.5), read(" 1,5 "));
    try std.testing.expectEqual(@as(?f64, null), read("1.5x"));
    try std.testing.expectEqual(@as(?f64, null), read("nan"));
    const l = NumberOptions{ .min = 256, .max = 262144, .log = true };
    try std.testing.expectApproxEqRel(@as(f64, 8192), valueAt(placeOf(8192, l), l), 1e-5);
}
