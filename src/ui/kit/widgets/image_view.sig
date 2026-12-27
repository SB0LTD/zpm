//! A picture to look at closely: the wheel zooms at the pointer, dragging
//! moves it, + - 0 and the arrow keys do the same.

const std = @import("std");
const canvas = @import("../canvas.sig");
const ui_mod = @import("ui.sig");
const layout = @import("layout.sig");
const basic = @import("basic.sig");

const Ui = ui_mod.Ui;
const Rect = canvas.Rect;

/// Keep one in your state for each picture shown.
pub const ImageView = struct {
    /// Screen pixels per picture pixel; 0: fit the picture into the view.
    zoom: f32 = 0,
    /// The picture's point in the middle of the view, from its centre.
    x: f32 = 0,
    y: f32 = 0,
    /// Asked from outside, by a key of the window it is in: zoom by this.
    wish: f32 = 1,

    pub fn fit(v: *ImageView) void {
        v.* = .{};
    }
};

pub const MAX_ZOOM: f32 = 32;

/// `w` and `h`: the picture's size in its own pixels. True when the view
/// moved. `under` draws what is seen through a transparent picture.
pub fn imageView(ui: *Ui, rect: Rect, key: []const u8, v: *ImageView, image: canvas.ImageId, w: f32, h: f32, o: struct { name: []const u8 = "Picture", toolbar: bool = true, under: ?*const fn (ui: *Ui, r: Rect) void = null }) bool {
    ui.push(key);
    defer ui.pop();
    const t = ui.theme;
    const fit = @min(1, @min(rect.w / @max(1, w), rect.h / @max(1, h)));
    const was = v.*;
    var zoom = if (v.zoom > 0) v.zoom else fit;
    const i = ui.interact(rect, "view", .{ .role = .image, .label = o.name, .value = ui.print("{d:.0}%", .{zoom * 100}), .activate = false, .cursor = .move });
    ui.takeWheel(rect, i.id, .{ true, true, false, false });
    const wheel = ui.wheelOf(i.id).y;
    // Zoom about a point of the view, from its middle.
    var px = ui.mouse.x - rect.x - rect.w / 2;
    var py = ui.mouse.y - rect.y - rect.h / 2;
    var by: f32 = if (wheel != 0) std.math.pow(f32, 1.2, wheel) else 1;
    by *= v.wish;
    v.wish = 1;
    var reset = i.pressed and i.clicks == 2;
    if (i.focused) {
        while (ui.press(i.id, .equal) or ui.press(i.id, .pad_add) or ui.pressWith(i.id, .{ .shift = true }, .equal)) by *= 1.25;
        while (ui.press(i.id, .minus) or ui.press(i.id, .pad_subtract)) by /= 1.25;
        if (ui.press(i.id, .@"0")) reset = true;
        const step = 40 / zoom;
        while (ui.press(i.id, .left)) v.x -= step;
        while (ui.press(i.id, .right)) v.x += step;
        while (ui.press(i.id, .up)) v.y -= step;
        while (ui.press(i.id, .down)) v.y += step;
    }
    if (wheel == 0) {
        px = 0;
        py = 0;
    }
    const last = ui.keep(i.id, "last", canvas.Vec2, .{ .x = 0, .y = 0 });
    if (i.held and !i.pressed) {
        v.x -= (ui.mouse.x - last.x) / zoom;
        v.y -= (ui.mouse.y - last.y) / zoom;
    }
    if (i.held) last.* = ui.mouse;

    if (by != 1) {
        const to = std.math.clamp(zoom * by, @min(fit, 0.05), MAX_ZOOM);
        v.x += px / zoom - px / to;
        v.y += py / zoom - py / to;
        zoom = to;
        v.zoom = to;
    }
    if (reset) {
        v.* = .{ .zoom = if (v.zoom > 0) 0 else 1 };
        zoom = if (v.zoom > 0) v.zoom else fit;
    }
    hold(v, rect, w, h, zoom);
    ui.ok(t.inset(ui.list, rect, t.radius, t.edge(t.accent, 0.25)));
    ui.ok(ui.list.pushRoundClip(rect.inset(1), t.radius - 1));
    const r = Rect.init(rect.x + rect.w / 2 - (w / 2 + v.x) * zoom, rect.y + rect.h / 2 - (h / 2 + v.y) * zoom, w * zoom, h * zoom);
    if (image != .none) if (o.under) |under| under(ui, r);
    // (no picture yet: a place for it)
    if (image == .none) basic.icon(ui, rect, .image, 32, t.faint) else ui.ok(ui.list.image(image, r, .{}));
    ui.ok(ui.list.popClip());
    if (i.ring) ui.ok(t.focusRing(ui.list, rect, t.radius));
    if (o.toolbar) {
        const s = t.control;
        const label_w = basic.textWidth(ui, "3200%", .small) + 12;
        const bar = Rect.init(rect.right() - 3 * s - label_w - 14, rect.bottom() - s - 14, 3 * s + label_w + 4, s + 4);
        ui.ok(t.sheet(ui.list, bar, t.radius, t.popup, 5));
        var row = layout.row(bar.inset(2), .{});
        if (basic.iconButton(ui, row.next(s), "out", .zoom_out, "Zoom out", .{ .keep_focus = true })) scaleBy(v, zoom, 0.8, fit);
        ui.ok(ui.sys.label(ui.list, row.next(label_w), ui.print("{d:.0}%", .{zoom * 100}), t.style(.small), t.text, .center));
        if (basic.iconButton(ui, row.next(s), "in", .zoom_in, "Zoom in", .{ .keep_focus = true })) scaleBy(v, zoom, 1.25, fit);
        if (basic.iconButton(ui, row.next(s), "fit", .fit, "Fit", .{ .keep_focus = true })) v.fit();
    }
    if (std.meta.eql(was, v.*)) return false;
    ui.again();
    return true;
}

fn scaleBy(v: *ImageView, zoom: f32, by: f32, fit: f32) void {
    v.zoom = std.math.clamp(zoom * by, @min(fit, 0.05), MAX_ZOOM);
}

/// Keep the picture in the view: no empty side while it is larger.
fn hold(v: *ImageView, rect: Rect, w: f32, h: f32, zoom: f32) void {
    const mx = @max(0, w / 2 - rect.w / 2 / zoom);
    const my = @max(0, h / 2 - rect.h / 2 / zoom);
    v.x = std.math.clamp(v.x, -mx, mx);
    v.y = std.math.clamp(v.y, -my, my);
}
