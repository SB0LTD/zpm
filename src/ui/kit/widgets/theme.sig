//! What the widgets look like, as run-time tokens: our glass style in dark
//! (the default), light and high contrast, with a choice of accent, density,
//! text size, translucency and reduced motion. `make` builds one; it is a
//! plain value the application keeps and passes to `Ui.begin`.
//!
//! `make` also guarantees legibility: every ink is moved towards white or
//! black until it stands at least 4.5:1 on the surfaces it is used on.

const std = @import("std");
const canvas = @import("../canvas.sig");
const glass = @import("../glass.sig");
const text = @import("../text.sig");

pub const Color = canvas.Color;
const Rect = canvas.Rect;
const List = canvas.List;
const alpha = canvas.withAlpha;
const mix = canvas.mix;
const Base = glass.Theme;

pub const Mode = enum { dark, light, contrast };
pub const Accent = enum { violet, cyan, mint, amber, rose, blue };
pub const Density = enum { compact, cozy, roomy };

pub const Options = struct {
    mode: Mode = .dark,
    accent: Accent = .violet,
    density: Density = .cozy,
    /// Size of body text in logical pixels (10 to 28).
    font_size: f32 = 14,
    /// Nothing slides or fades; states change at once.
    reduced_motion: bool = false,
    /// 0.3 to 1: how solid the whole window is. High contrast is always solid.
    opacity: f32 = @as(f32, glass.WINDOW_OPACITY) / 255,
    /// 0 (solid) to 1: how much shows through panels and the window.
    translucency: f32 = 0.35,
    /// The user's own colours instead of the mode's. A background is kept
    /// dark in dark modes and light in the light one, and text is moved until
    /// it can be read.
    own_accent: ?Color = null,
    own_background: ?Color = null,
    own_text: ?Color = null,
    /// 0 to 1, 0.5 as designed: how far text and edges stand out.
    contrast: f32 = 0.5,
    /// 0 to 1, 0.5 as designed: strength of edges.
    outline: f32 = 0.5,
    /// Size of code; null follows `font_size`.
    code_size: ?f32 = null,
    /// Menus and dialogs let a little through.
    glass_popups: bool = true,
};

/// A picture behind the page.
pub const Wallpaper = struct {
    image: canvas.ImageId,
    w: f32,
    h: f32,
    fit: enum { fill, fit, stretch, original, width, height } = .fill,
    /// 1: as `fit` gives it.
    zoom: f32 = 1,
    /// 0 to 1.
    visibility: f32 = 1,
    /// 0 to 1: how far it goes over into the page colour towards the bottom.
    fade: f32 = 0,

    /// Where it goes on a page of this size; it may reach beyond it.
    pub fn place(p: Wallpaper, r: Rect) Rect {
        const x = r.w / p.w;
        const y = r.h / p.h;
        const k: [2]f32 = switch (p.fit) {
            .fill => @splat(@max(x, y)),
            .fit => @splat(@min(x, y)),
            .stretch => .{ x, y },
            .original => .{ 1, 1 },
            .width => @splat(x),
            .height => @splat(y),
        };
        const w = p.w * k[0] * p.zoom;
        const h = p.h * k[1] * p.zoom;
        return Rect.init(r.x + (r.w - w) / 2, r.y + (r.h - h) / 2, w, h);
    }
};

/// The meaning of a colour. `neutral` is grey.
pub const Tone = enum { neutral, accent, info, good, warn, bad };

pub const ToneColors = struct {
    /// Text and icons on any surface.
    ink: Color,
    /// A quiet filled background, and its edge.
    fill: Color,
    line: Color,
    /// Text on `fill`.
    on_fill: Color,
    /// The strong colour itself: bars, dots, chart lines.
    solid: Color,
};

pub const TextStyle = enum { body, strong, small, tiny, title, heading, display, code };

const WHITE = Color{ 1, 1, 1, 1 };
const BLACK = Color{ 0, 0, 0, 1 };
/// What `make` aims for; the test asks for 4.5.
const AIM: f32 = 4.7;

pub const Theme = struct {
    options: Options,
    // Page and surfaces, from the back to the front.
    page_top: Color,
    page_bottom: Color,
    surface: Color,
    raised: Color,
    /// Menus, dialogs, tooltips: nearly solid, whatever the translucency.
    popup: Color,
    /// Sunken: inputs and tracks.
    well: Color,
    // Content.
    text: Color,
    muted: Color,
    /// Disabled text and placeholders of disabled controls.
    faint: Color,
    stroke: Color,
    shadow: Color,
    light: Color,
    // Accent.
    accent: Color,
    accent2: Color,
    /// The filled button and text on it.
    fill: Color,
    on_fill: Color,
    danger_fill: Color,
    focus: Color,
    selection: Color,
    /// Washes over a surface under the pointer, pressed, chosen.
    hover: Color,
    press: Color,
    chosen: Color,
    scrim: Color,
    tones: [6]ToneColors,
    /// Colours of chart series, in this order.
    series: [8]Color,
    // Sizes.
    control: f32,
    row: f32,
    gap: f32,
    pad: f32,
    radius: f32,
    panel_radius: f32,
    /// 0 to 1: strength of glows.
    glow: f32,
    motion: bool,
    /// For the window: how solid it is, of 255.
    window_opacity: u8,
    /// Drawn by `backdrop`; `make` leaves it empty.
    wallpaper: ?Wallpaper = null,

    pub fn tone(t: *const Theme, which: Tone) ToneColors {
        return t.tones[@intFromEnum(which)];
    }

    pub fn style(t: *const Theme, which: TextStyle) text.Style {
        const s = t.options.font_size;
        return switch (which) {
            .body => .{ .size = s },
            .strong => .{ .size = s, .weight = .medium },
            .small => .{ .size = s * 0.88 },
            .tiny => .{ .size = s * 0.79, .weight = .medium },
            .title => .{ .size = s * 1.18, .weight = .bold, .heading = true },
            .heading => .{ .size = s * 1.55, .weight = .bold, .heading = true },
            .display => .{ .size = s * 2.1, .weight = .light, .heading = true },
            .code => .{ .size = t.options.code_size orelse (s * 0.93), .mono = true },
        };
    }

    /// Lines of a paragraph are this far apart.
    pub fn leading(t: *const Theme, which: TextStyle) f32 {
        return @round(t.style(which).size * @as(f32, switch (which) {
            .heading, .display, .title => 1.3,
            else => 1.5,
        }));
    }

    // ── Surfaces: the glass kit's formulas with these tokens ────────────────

    pub fn backdrop(t: *const Theme, l: *List, r: Rect) canvas.Error!void {
        try l.gradient(r, 0, t.page_top, t.page_bottom, .down);
        if (t.wallpaper) |p| if (p.visibility > 0 and t.options.mode != .contrast) {
            try l.pushClip(r);
            // Held back, so that text on the page itself stays readable.
            const dim: f32 = if (t.options.mode == .light) 1 else 0.5;
            try l.image(p.image, p.place(r), .{ .tint = .{ dim, dim, dim, p.visibility * @as(f32, if (t.options.mode == .light) 0.5 else 0.8) } });
            if (p.fade > 0) try l.gradient(r, 0, alpha(t.page_bottom, p.fade * 0.4), alpha(t.page_bottom, p.fade), .down);
            try l.popClip();
        };
        if (t.glow == 0) return;
        const m = @max(r.w, r.h);
        const k: f32 = if (t.options.mode == .light) 1.3 else 1;
        try l.radial(Rect.init(r.x - m * 0.30, r.y - m * 0.42, m * 0.95, m * 0.80), alpha(t.accent, 0.15 * k), alpha(t.accent, 0));
        try l.radial(Rect.init(r.right() - m * 0.55, r.bottom() - m * 0.40, m * 0.90, m * 0.75), alpha(t.accent2, 0.09 * k), alpha(t.accent2, 0));
    }

    /// A sheet of glass; `elevation` 0 (flat) to about 14.
    pub fn sheet(t: *const Theme, l: *List, r: Rect, radius: f32, base: Color, elevation: f32) canvas.Error!void {
        if (elevation > 0) {
            try l.shadow(r, radius, 6 + elevation * 2.4, 0, elevation * 1.2, alpha(t.shadow, t.shadow[3] * 0.92));
            try l.shadow(r, radius, 3, 0, 1, alpha(t.shadow, t.shadow[3] * 0.78));
        }
        try l.roundRect(r, radius, base);
        if (t.options.mode != .contrast) {
            const lit = if (t.options.mode == .light) WHITE else brighten(base, 1.42);
            try l.gradientEx(r, canvas.same(radius), alpha(lit, 0.34), alpha(lit, 0), .{ .x = r.x, .y = r.y }, .{ .x = r.x, .y = r.y + @min(r.h, 220) });
        }
        try l.outline(r, radius, 1, t.edge(t.accent, 0.35));
        try t.topLight(l, r, radius, 0.13);
    }

    pub fn inset(t: *const Theme, l: *List, r: Rect, radius: f32, line: Color) canvas.Error!void {
        try l.roundRect(r, radius, t.well);
        if (t.options.mode != .contrast)
            try l.gradientEx(r, canvas.same(radius), alpha(t.shadow, t.shadow[3] * 0.6), alpha(t.shadow, 0), .{ .x = r.x, .y = r.y }, .{ .x = r.x, .y = r.y + @min(r.h, 8) });
        try l.outline(r, radius, 1, line);
    }

    pub const Look = enum { idle, hover, pressed, disabled };

    pub fn button(t: *const Theme, l: *List, r: Rect, radius: f32, color: Color, look: Look) canvas.Error!void {
        const body = buttonBody(color, look, t);
        if (look == .hover and t.glow > 0) try l.glow(r, radius, 14, alpha(color, 0.30 * t.glow));
        if (look == .idle or look == .hover) try l.shadow(r, radius, 5, 0, 2, alpha(t.shadow, t.shadow[3] * 0.8));
        if (t.options.mode == .contrast) {
            try l.roundRect(r, radius, body);
            return l.outline(r, radius, if (look == .hover) 2 else 1, if (look == .disabled) t.stroke else t.text);
        }
        try l.gradient(r, radius, mix(body, WHITE, if (look == .disabled) 0.02 else GLINT), brighten(body, 0.90), .down);
        const rim = if (look == .hover) WHITE else brighten(color, 1.35);
        try l.outline(r, radius, 1, alpha(rim, if (look == .disabled) 0.16 else if (look == .hover) 0.42 else 0.34));
        if (look != .disabled) try t.topLight(l, r, radius, 0.22);
    }

    /// A stroke tinted towards `c`.
    pub fn edge(t: *const Theme, c: Color, amount: f32) Color {
        if (t.options.mode == .contrast) return t.stroke;
        return alpha(mix(t.stroke, c, amount), t.stroke[3]);
    }

    pub fn divider(t: *const Theme, l: *List, x: f32, y: f32, w: f32) canvas.Error!void {
        if (t.options.mode == .contrast) return l.rect(Rect.init(x, y, w, 1), t.stroke);
        const c = t.accent;
        try l.gradient(Rect.init(x, y, w / 2, 1), 0, alpha(c, 0), alpha(c, 0.5), .right);
        try l.gradient(Rect.init(x + w / 2, y, w / 2, 1), 0, alpha(c, 0.5), alpha(c, 0), .right);
    }

    pub fn focusRing(t: *const Theme, l: *List, r: Rect, radius: f32) canvas.Error!void {
        if (t.glow > 0) try l.glow(r.inset(-2), radius + 2, 6, alpha(t.focus, 0.35 * t.glow));
        try l.outline(r.inset(-2), radius + 2, if (t.options.mode == .contrast) 3 else 1.5, t.focus);
    }

    fn topLight(t: *const Theme, l: *List, r: Rect, radius: f32, strength: f32) canvas.Error!void {
        if (r.w <= 2 * radius or t.options.mode == .contrast) return;
        const half = (r.w - 2 * radius) / 2;
        const y = r.y + 1 / l.scale;
        const c = alpha(t.light, if (t.options.mode == .light) strength * 4 else strength);
        try l.gradient(Rect.init(r.x + radius, y, half, 1 / l.scale), 0, alpha(c, 0), c, .right);
        try l.gradient(Rect.init(r.x + radius + half, y, half, 1 / l.scale), 0, c, alpha(c, 0), .right);
    }
};

const GLINT: f32 = 0.13;

fn buttonBody(color: Color, look: Theme.Look, t: *const Theme) Color {
    return switch (look) {
        .idle => color,
        .hover => brighten(color, 1.14),
        .pressed => brighten(color, 0.86),
        .disabled => mix(color, alpha(t.surface, 1), 0.68),
    };
}

pub fn brighten(c: Color, k: f32) Color {
    return .{ @min(1, c[0] * k), @min(1, c[1] * k), @min(1, c[2] * k), c[3] };
}

/// `top` drawn over the opaque `under`.
pub fn over(top: Color, under: Color) Color {
    return alpha(mix(alpha(under, 1), alpha(top, 1), top[3]), 1);
}

/// `c` moved towards `to` until it stands out from every one of `grounds`.
fn legible(c: Color, to: Color, grounds: []const Color, aim: f32) Color {
    var out = alpha(c, 1);
    for (0..60) |_| {
        var worst: f32 = 100;
        for (grounds) |g| worst = @min(worst, canvas.contrast(out, g));
        if (worst >= aim) break;
        out = mix(out, to, 0.06);
    }
    return out;
}

/// A button's colour, darkened until `on` can be read on its brightest state.
fn legibleFill(c: Color, on: Color) Color {
    var out = alpha(c, 1);
    for (0..80) |_| {
        if (canvas.contrast(on, mix(brighten(out, 1.14), WHITE, GLINT)) >= AIM) break;
        out = brighten(out, 0.96);
    }
    return out;
}

fn accentOf(a: Accent) [2]Color {
    return switch (a) {
        .violet => .{ Base.violet, Base.cyan },
        .cyan => .{ Base.cyan, Base.violet },
        .mint => .{ Base.mint, Base.cyan },
        .amber => .{ Base.amber, Base.violet },
        .rose => .{ .{ 1.0, 0.42, 0.62, 1 }, Base.violet },
        .blue => .{ .{ 0.36, 0.56, 1.0, 1 }, Base.cyan },
    };
}

pub fn make(o_: Options) Theme {
    var o = o_;
    o.font_size = std.math.clamp(o.font_size, 10, 28);
    o.translucency = std.math.clamp(o.translucency, 0, 1);
    o.opacity = std.math.clamp(o.opacity, 0.3, 1);
    o.contrast = std.math.clamp(o.contrast, 0, 1);
    o.outline = std.math.clamp(o.outline, 0, 1);
    var acc = accentOf(o.accent);
    if (o.own_accent) |c| acc[0] = alpha(c, 1);
    const light = o.mode == .light;
    const high = o.mode == .contrast;
    const see = if (high) 0 else o.translucency;
    var t: Theme = undefined;
    t.options = o;
    t.wallpaper = null;
    t.accent = acc[0];
    t.accent2 = acc[1];
    t.motion = !o.reduced_motion;
    t.glow = if (high) 0 else if (light) 0.6 else 1;
    t.window_opacity = if (high) 255 else @intFromFloat(@round(255 * o.opacity));
    switch (o.mode) {
        .dark => {
            t.page_top = Base.canvas;
            t.page_bottom = Base.backdrop;
            t.surface = alpha(Base.surface, 1 - see * 0.30);
            t.raised = alpha(Base.surface_raised, 1 - see * 0.30);
            t.popup = alpha(mix(Base.surface_raised, Base.surface, 0.35), 1 - see * 0.06);
            t.well = alpha(mix(Base.canvas, Base.backdrop, 0.3), 0.92);
            t.text = Base.text;
            t.muted = .{ 0.66, 0.65, 0.79, 1 };
            t.faint = .{ 0.47, 0.46, 0.60, 1 };
            t.stroke = alpha(Base.stroke, 0.62);
            t.shadow = Base.shadow;
            t.light = WHITE;
            t.hover = .{ 1, 1, 1, 0.055 };
            t.press = .{ 1, 1, 1, 0.09 };
            t.chosen = alpha(acc[0], 0.20);
            t.scrim = .{ 0.004, 0.004, 0.016, 0.62 };
            t.selection = alpha(acc[0], 0.42);
        },
        .light => {
            t.page_top = .{ 0.955, 0.950, 0.990, 1 };
            t.page_bottom = .{ 0.905, 0.920, 0.970, 1 };
            t.surface = .{ 0.985, 0.985, 1.0, 1 - see * 0.45 };
            t.raised = .{ 0.955, 0.955, 0.988, 1 - see * 0.35 };
            t.popup = .{ 0.985, 0.985, 1.0, 1 - see * 0.05 };
            t.well = .{ 1, 1, 1, 0.85 };
            t.text = .{ 0.085, 0.075, 0.170, 1 };
            t.muted = .{ 0.33, 0.32, 0.46, 1 };
            t.faint = .{ 0.52, 0.51, 0.62, 1 };
            t.stroke = .{ 0.50, 0.48, 0.68, 0.42 };
            t.shadow = .{ 0.16, 0.13, 0.34, 0.17 };
            t.light = WHITE;
            t.hover = .{ 0.2, 0.15, 0.45, 0.055 };
            t.press = .{ 0.2, 0.15, 0.45, 0.10 };
            t.chosen = alpha(acc[0], 0.17);
            t.scrim = .{ 0.10, 0.09, 0.20, 0.38 };
            t.selection = alpha(acc[0], 0.30);
        },
        .contrast => {
            t.page_top = BLACK;
            t.page_bottom = BLACK;
            t.surface = BLACK;
            t.raised = .{ 0.06, 0.06, 0.08, 1 };
            t.popup = BLACK;
            t.well = BLACK;
            t.text = WHITE;
            t.muted = .{ 0.88, 0.88, 0.92, 1 };
            t.faint = .{ 0.62, 0.62, 0.68, 1 };
            t.stroke = .{ 0.80, 0.80, 0.86, 1 };
            t.shadow = .{ 0, 0, 0, 0.9 };
            t.light = WHITE;
            t.hover = .{ 1, 1, 1, 0.16 };
            t.press = .{ 1, 1, 1, 0.24 };
            t.chosen = alpha(acc[0], 0.36);
            t.scrim = .{ 0, 0, 0, 0.8 };
            t.selection = alpha(acc[0], 0.55);
        },
    }
    const to = if (light) BLACK else WHITE;
    if (!high) {
        if (o.own_background) |c| {
            const far = legible(c, if (light) WHITE else BLACK, &.{to}, 13);
            t.page_top = far;
            t.page_bottom = mix(far, BLACK, if (light) 0.05 else 0.25);
            t.surface = alpha(mix(far, WHITE, if (light) 0.6 else 0.05), t.surface[3]);
            t.raised = alpha(mix(far, WHITE, if (light) 0.25 else 0.09), t.raised[3]);
            t.popup = alpha(mix(far, WHITE, if (light) 0.6 else 0.07), t.popup[3]);
            t.well = alpha(mix(far, if (light) WHITE else BLACK, if (light) 0.8 else 0.25), t.well[3]);
        }
        if (o.own_text) |c| {
            t.text = alpha(c, 1);
            t.muted = mix(t.text, t.page_top, 0.3);
        }
        t.stroke[3] = @min(1, t.stroke[3] * (0.5 + o.contrast) * o.outline * 2);
        if (!o.glass_popups) t.popup[3] = 1;
    }
    // More contrast asks for more than what is needed to read.
    const aim = AIM + @max(0, o.contrast - 0.5) * 2 * (if (light) @as(f32, 4.5) else 6);
    // The lightest (dark modes) and darkest (light mode) grounds text meets.
    var grounds: [GROUNDS]Color = undefined;
    groundsOf(&t, &grounds);
    // A bright accent of the user's own, with a bright desktop behind the
    // window: the chosen row gives way to its text, but stays to be seen.
    for (0..6) |_| {
        if (@min(canvas.contrast(to, grounds[8]), canvas.contrast(to, grounds[9])) >= AIM * 1.05) break;
        t.chosen[3] *= 0.9;
        groundsOf(&t, &grounds);
    }
    t.text = legible(t.text, to, &grounds, aim);
    t.muted = legible(if (o.contrast < 0.5) mix(t.muted, t.faint, 0.5 - o.contrast) else t.muted, to, &grounds, aim);
    t.on_fill = WHITE;
    t.fill = legibleFill(if (light) acc[0] else if (high) mix(acc[0], BLACK, 0.45) else mix(acc[0], Base.surface_high, 0.45), t.on_fill);
    t.danger_fill = legibleFill(if (light) Base.danger else mix(Base.danger, Base.surface_high, 0.35), t.on_fill);
    t.focus = if (high) .{ 1, 0.92, 0.25, 1 } else legible(Base.cyan, to, &.{ alpha(t.surface, 1), alpha(t.page_top, 1) }, 3.2);
    for (&t.tones, 0..) |*c, i| {
        const solid: Color = switch (@as(Tone, @enumFromInt(i))) {
            .neutral => if (light) .{ 0.42, 0.41, 0.56, 1 } else .{ 0.60, 0.59, 0.74, 1 },
            .accent => acc[0],
            .info => Base.cyan,
            .good => Base.mint,
            .warn => Base.amber,
            .bad => Base.danger,
        };
        const fill = if (light) alpha(mix(WHITE, solid, 0.17), 0.95) else if (high) BLACK else alpha(brighten(solid, 0.26), 0.92);
        c.* = .{
            .solid = if (light) legible(solid, BLACK, &.{alpha(t.surface, 1)}, 2.6) else solid,
            .ink = legible(solid, to, &grounds, AIM),
            .fill = fill,
            .line = alpha(solid, if (high) 1 else 0.62),
            .on_fill = legible(mix(solid, t.text, 0.35), to, &.{over(fill, if (light) t.page_bottom else t.raised)}, AIM),
        };
    }
    // In this order neighbours differ for colour-blind readers too, on each
    // ground (checked with a palette validator); keep the order.
    const hues: [8]u24 = if (light)
        .{ 0x7A45D6, 0x0E8FC4, 0x148A5A, 0xB87408, 0xD23F78, 0x7A9120, 0x3F63D8, 0xC2501F }
    else
        .{ 0x9465E8, 0x1C9FD8, 0x1FA678, 0xC98414, 0xE0508A, 0x8FA32A, 0x4F6FF0, 0xD9663A };
    for (&t.series, hues) |*c, h| c.* = if (high) mix(canvas.rgb(h), WHITE, 0.25) else canvas.rgb(h);
    const s = o.font_size;
    const k: [4]f32 = switch (o.density) {
        .compact => .{ 2.0, 1.95, 0.43, 0.72 },
        .cozy => .{ 2.4, 2.35, 0.57, 1.0 },
        .roomy => .{ 2.9, 2.9, 0.80, 1.4 },
    };
    t.control = @round(s * k[0]);
    t.row = @round(s * k[1]);
    t.gap = @round(s * k[2]);
    t.pad = @round(s * k[3]);
    t.radius = 8;
    t.panel_radius = glass.RADIUS;
    return t;
}

const GROUNDS = 12;

/// The surfaces ordinary text stands on, as they look over the page, with
/// the washes and the page's own light, and with a white and a black desktop
/// showing through the window.
fn groundsOf(t: *const Theme, out: *[GROUNDS]Color) void {
    const lit = over(alpha(t.accent, if (t.glow == 0) 0 else 0.15), t.page_top);
    const washed = [6]Color{
        lit,
        over(t.surface, lit),
        over(t.hover, over(t.raised, lit)),
        over(t.press, over(t.popup, t.page_top)),
        over(t.chosen, over(t.surface, lit)),
        over(t.well, over(t.surface, t.page_bottom)),
    };
    const w = @as(f32, @floatFromInt(t.window_opacity)) / 255;
    for (washed, 0..) |g, i| {
        out[2 * i] = mix(WHITE, g, w);
        out[2 * i + 1] = mix(BLACK, g, w);
    }
}

test "text stands at least 4.5 to 1 on every surface, in every theme" {
    var worst: f32 = 100;
    for (std.enums.values(Mode)) |mode| for (std.enums.values(Accent)) |accent| for ([_]f32{ 0, 0.35, 1 }) |see| {
        const t = make(.{ .mode = mode, .accent = accent, .translucency = see });
        var grounds: [GROUNDS]Color = undefined;
        groundsOf(&t, &grounds);
        for (grounds) |g| {
            for ([_]Color{ t.text, t.muted }) |c| worst = @min(worst, canvas.contrast(c, g));
            for (t.tones) |c| worst = @min(worst, canvas.contrast(c.ink, g));
        }
        for (t.tones) |c| for ([_]Color{ t.page_top, t.page_bottom, over(t.popup, t.page_top), over(t.raised, t.page_top) }) |g|
            try std.testing.expect(canvas.contrast(c.on_fill, over(c.fill, g)) >= 4.5);
        for ([_]Color{ t.fill, t.danger_fill }) |f| for ([_]Theme.Look{ .idle, .hover, .pressed }) |look| {
            const body = buttonBody(f, look, &t);
            try std.testing.expect(canvas.contrast(t.on_fill, mix(body, WHITE, GLINT)) >= 4.5);
        };
        // Selected text, and the focus ring against its surface.
        try std.testing.expect(canvas.contrast(t.text, over(t.selection, over(t.well, t.page_top))) >= 4.5);
        try std.testing.expect(canvas.contrast(t.focus, over(t.surface, t.page_top)) >= 3);
    };
    try std.testing.expect(worst >= 4.5);
}

test "the user's own colours and every contrast stay readable" {
    const colors = [_]Color{ WHITE, BLACK, .{ 1, 0, 0, 1 }, .{ 0, 0.4, 1, 1 }, .{ 1, 0.95, 0.2, 1 }, .{ 0.5, 0.5, 0.5, 1 } };
    for ([_]Mode{ .dark, .light }) |mode| for (colors) |back| for (colors) |ink| for ([_]f32{ 0, 0.5, 1 }) |k| {
        const t = make(.{ .mode = mode, .own_background = back, .own_text = ink, .own_accent = ink, .contrast = k });
        var grounds: [GROUNDS]Color = undefined;
        groundsOf(&t, &grounds);
        for (grounds) |g| for ([_]Color{ t.text, t.muted }) |c| try std.testing.expect(canvas.contrast(c, g) >= 4.5);
        for ([_]Theme.Look{ .idle, .hover, .pressed }) |look| try std.testing.expect(canvas.contrast(t.on_fill, mix(buttonBody(t.fill, look, &t), WHITE, GLINT)) >= 4.5);
    };
    const usual = make(.{});
    try std.testing.expect(make(.{ .outline = 0 }).stroke[3] == 0 and make(.{ .outline = 1 }).stroke[3] > usual.stroke[3]);
    try std.testing.expect(canvas.contrast(make(.{ .contrast = 1 }).muted, usual.page_top) > canvas.contrast(usual.muted, usual.page_top) + 1);
    try std.testing.expectEqual(@as(f32, 20), make(.{ .code_size = 20 }).style(.code).size);
}

test "a wallpaper covers the page, or keeps its shape" {
    const page = Rect.init(0, 0, 1000, 500);
    var p = Wallpaper{ .image = .none, .w = 400, .h = 400 };
    try std.testing.expectEqual(Rect.init(0, -250, 1000, 1000), p.place(page));
    p.fit = .fit;
    try std.testing.expectEqual(Rect.init(250, 0, 500, 500), p.place(page));
    p.fit = .original;
    p.zoom = 0.5;
    try std.testing.expectEqual(Rect.init(400, 150, 200, 200), p.place(page));
}

test "sizes follow the text size and the density; the default is the glass look" {
    const a = make(.{});
    const b = make(.{ .font_size = 28 });
    try std.testing.expectEqual(@as(f32, 34), a.control);
    try std.testing.expect(b.control > a.control * 1.9);
    try std.testing.expect(make(.{ .density = .compact }).control < a.control and make(.{ .density = .roomy }).control > a.control);
    try std.testing.expectEqual(glass.WINDOW_OPACITY, a.window_opacity);
    try std.testing.expectEqual(255, make(.{ .opacity = 1 }).window_opacity);
    try std.testing.expectEqual(255, make(.{ .opacity = 0.5, .mode = .contrast }).window_opacity);
    // Never so clear that the window is lost.
    try std.testing.expectEqual(77, make(.{ .opacity = 0 }).window_opacity);
    try std.testing.expectEqual(Base.text, a.text);
    try std.testing.expect(!make(.{ .reduced_motion = true }).motion);
}
