//! The glass look of zpm's render/materials, drawn through the canvas: the
//! same Theme tokens and the same surfaces (panel, inset, button, badge,
//! divider), top-left origin, antialiased.

const canvas = @import("canvas.sig");
const materials = @import("materials");

pub const Theme = materials.Theme;
pub const Interaction = materials.Interaction;

const List = canvas.List;
const Rect = canvas.Rect;
const Color = canvas.Color;
const Error = canvas.Error;
const alpha = canvas.withAlpha;

/// The design's corner radius for panels.
pub const RADIUS: f32 = 12;
/// Window opacity (of 255) the look is made for.
pub const WINDOW_OPACITY: u8 = 236;

/// The page behind everything: night blue with soft violet and cyan light.
pub fn backdrop(l: *List, r: Rect) Error!void {
    try l.gradient(r, 0, Theme.canvas, Theme.backdrop, .down);
    const m = @max(r.w, r.h);
    try l.radial(Rect.init(r.x - m * 0.30, r.y - m * 0.42, m * 0.95, m * 0.80), alpha(Theme.violet, 0.15), alpha(Theme.violet, 0));
    try l.radial(Rect.init(r.right() - m * 0.55, r.bottom() - m * 0.40, m * 0.90, m * 0.75), alpha(Theme.cyan, 0.09), alpha(Theme.cyan, 0));
}

/// A raised sheet of glass. `elevation` 0 (flat) to about 10.
pub fn panel(l: *List, r: Rect, radius: f32, base: Color, accent: Color, elevation: f32) Error!void {
    if (elevation > 0) {
        try l.shadow(r, radius, 6 + elevation * 2.4, 0, elevation * 1.2, alpha(Theme.shadow, 0.42));
        try l.shadow(r, radius, 3, 0, 1, alpha(Theme.shadow, 0.36));
    }
    try l.roundRect(r, radius, base);
    // Light from above, thin edge, a highlight along the top.
    const lit = materials.scaleRgb(base, 1.42);
    try l.gradientEx(r, canvas.same(radius), alpha(lit, 0.34), alpha(lit, 0), .{ .x = r.x, .y = r.y }, .{ .x = r.x, .y = r.y + @min(r.h, 220) });
    try l.outline(r, radius, 1, alpha(materials.mix(Theme.stroke, accent, 0.35), 0.55));
    try topLight(l, r, radius, 0.13);
}

/// A sunken field: text inputs, wells, tracks.
pub fn inset(l: *List, r: Rect, radius: f32, base: Color, accent: Color) Error!void {
    try l.roundRect(r, radius, base);
    try l.gradientEx(r, canvas.same(radius), alpha(Theme.shadow, 0.42), alpha(Theme.shadow, 0), .{ .x = r.x, .y = r.y }, .{ .x = r.x, .y = r.y + @min(r.h, 10) });
    try l.outline(r, radius, 1, alpha(accent, 0.34));
}

pub fn button(l: *List, r: Rect, radius: f32, color: Color, state: Interaction) Error!void {
    const active = state == .hover or state == .selected;
    const off = state == .disabled;
    const body = if (off) materials.mix(color, Theme.surface, 0.68) else if (active) materials.scaleRgb(color, 1.14) else if (state == .pressed) materials.scaleRgb(color, 0.86) else color;
    if (active) try l.glow(r, radius, 14, alpha(color, 0.30));
    if (!off and state != .pressed) try l.shadow(r, radius, 5, 0, 2, alpha(Theme.shadow, 0.40));
    try l.gradient(r, radius, materials.mix(body, .{ 1, 1, 1, body[3] }, if (off) 0.02 else 0.13), materials.scaleRgb(body, 0.90), .down);
    try l.outline(r, radius, 1, alpha(if (active) Theme.text else materials.scaleRgb(color, 1.35), if (off) 0.16 else if (active) 0.42 else 0.34));
    if (!off) try topLight(l, r, radius, 0.22);
}

/// A small coloured pill.
pub fn badge(l: *List, r: Rect, color: Color) Error!void {
    try l.roundRect(r, r.h / 2, alpha(materials.scaleRgb(color, 0.26), 0.92));
    try l.outline(r, r.h / 2, 1, alpha(color, 0.62));
}

/// A line that fades out at both ends.
pub fn divider(l: *List, x: f32, y: f32, w: f32, accent: Color) Error!void {
    try l.gradient(Rect.init(x, y, w / 2, 1), 0, alpha(accent, 0), alpha(accent, 0.55), .right);
    try l.gradient(Rect.init(x + w / 2, y, w / 2, 1), 0, alpha(accent, 0.55), alpha(accent, 0), .right);
}

/// The keyboard focus ring around `r`.
pub fn focusRing(l: *List, r: Rect, radius: f32) Error!void {
    try l.glow(r.inset(-2), radius + 2, 6, alpha(Theme.cyan, 0.35));
    try l.outline(r.inset(-2), radius + 2, 1.5, alpha(Theme.cyan, 0.95));
}

fn topLight(l: *List, r: Rect, radius: f32, strength: f32) Error!void {
    if (r.w <= 2 * radius) return;
    const half = (r.w - 2 * radius) / 2;
    const y = r.y + 1 / l.scale;
    const c = Color{ 1, 1, 1, strength };
    try l.gradient(Rect.init(r.x + radius, y, half, 1 / l.scale), 0, alpha(c, 0), c, .right);
    try l.gradient(Rect.init(r.x + radius + half, y, half, 1 / l.scale), 0, c, alpha(c, 0), .right);
}
