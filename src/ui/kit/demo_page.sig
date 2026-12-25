//! One glass page with every primitive of the canvas and most scripts of
//! the text layer: the picture the software and OpenGL back ends are
//! compared on, and a look at the design.

const std = @import("std");
const canvas = @import("canvas.sig");
const glass = @import("glass.sig");
const text = @import("text.sig");

const Rect = canvas.Rect;
const Theme = glass.Theme;
const alpha = canvas.withAlpha;

pub const WIDTH = 1000;
pub const HEIGHT = 700;

pub const Pictures = struct {
    photo: canvas.ImageId,
    logo: canvas.ImageId,
    photo_px: [96 * 64 * 4]u8,
    logo_px: [32 * 32 * 4]u8,

    /// Two small pictures: an opaque one and one with soft edges.
    pub fn init(p: *Pictures, images: *canvas.Images) canvas.Error!void {
        for (0..64) |y| for (0..96) |x| {
            const o = p.photo_px[(y * 96 + x) * 4 ..][0..4];
            const hill = 40 + @as(i32, @intFromFloat(@sin(@as(f32, @floatFromInt(x)) * 0.12) * 8));
            o.* = if (y > hill) .{ 24, @intCast(60 + x / 2), 70, 255 } else .{ @intCast(90 + y * 2), @intCast(70 + y), @intCast(200 - y), 255 };
            const dx = @as(i32, @intCast(x)) - 70;
            const dy = @as(i32, @intCast(y)) - 16;
            if (dx * dx + dy * dy < 60) o.* = .{ 255, 214, 120, 255 };
        };
        for (0..32) |y| for (0..32) |x| {
            const dx = @as(f32, @floatFromInt(x)) - 15.5;
            const dy = @as(f32, @floatFromInt(y)) - 15.5;
            const d = @sqrt(dx * dx + dy * dy);
            p.logo_px[(y * 32 + x) * 4 ..][0..4].* = .{ 120, 220, 255, @intFromFloat(std.math.clamp((15 - d) * 40, 0, 255)) };
        };
        p.photo = try images.add(&p.photo_px, 96, 64, false);
        p.logo = try images.add(&p.logo_px, 32, 32, false);
    }
};

pub const paragraph = "The kit wraps mixed text: numbers like 1,234.5, long_identifiers_that_do_not_fit_on_a_line_at_all, emoji 🎉🚀 and עברית עם English בפנים, then goes on.";
pub const hebrew = "שלום! זהו משפט ארוך בעברית (עם סוגריים), מספרים כמו 10:30 ומילים ב-English, שנשבר לכמה שורות.";
pub const code = "fn main() !void {\n\tconst x: u32 = 0xFF; // ok\n\treturn draw(x, \"שלום\");\n}";

/// Record the page for a target of w x h logical pixels.
pub fn draw(l: *canvas.List, t: *text.System, p: *const Pictures) text.Error!void {
    const size = l.size();
    try glass.backdrop(l, Rect.init(0, 0, size.x, size.y));

    // The bar at the top.
    _ = try t.draw(l, 24, 38, "sbai studio", .{ .size = 20, .weight = .bold }, Theme.text);
    _ = try t.draw(l, 150, 38, "every primitive, both back ends", .{ .size = 13 }, Theme.text_muted);
    try glass.divider(l, 24, 54, size.x - 48, Theme.violet);

    // Text.
    const a = Rect.init(24, 72, 460, 330);
    try glass.panel(l, a, glass.RADIUS, Theme.surface, Theme.violet, 8);
    try l.pushClip(a.inset(1));
    var y = a.y + 30;
    for ([_]struct { s: []const u8, st: text.Style }{
        .{ .s = "Light, Regular, Medium and Bold", .st = .{ .size = 24, .weight = .light } },
        .{ .s = "Regular 14: AVATAR, fi, Ünïcødé, Ελλάδα, Привет", .st = .{} },
        .{ .s = "Medium 14: the quick brown fox jumps over", .st = .{ .weight = .medium } },
        .{ .s = "Bold and italic: the lazy dog", .st = .{ .weight = .bold, .italic = true } },
        .{ .s = "العربية متصلة ١٢٣ · 中文 日本語 한국어 · ไทย", .st = .{ .size = 15 } },
        .{ .s = "👋🏽 👩‍💻 🇮🇱 1️⃣ ❤️ ✅ ⚠️  ☎ ✓ → ∑ ⌘  \u{e123} \u{10FFFD}", .st = .{ .size = 16 } },
    }) |row| {
        _ = try t.draw(l, a.x + 18, y, row.s, row.st, Theme.text);
        y += 27;
    }
    var lines: [16]text.Line = undefined;
    const body = text.Style{ .size = 13 };
    var n = try t.wrap(paragraph, body, a.w - 36, &lines);
    try t.drawLines(l, a.x + 18, a.w - 36, y, 19, paragraph, lines[0..n], body, Theme.text_muted, .start);
    y += 19 * @as(f32, @floatFromInt(n)) + 8;
    n = try t.wrap(hebrew, body, a.w - 36, &lines);
    // A selection across directions, and a caret.
    var spans: [8]text.Span = undefined;
    const first = lines[0];
    const x0 = try t.lineX(hebrew, first, body, a.x + 18, a.w - 36, .start);
    for (spans[0..try t.selection(hebrew, first.range(), 11, 41, body, &spans)]) |s| {
        try l.roundRect(Rect.init(x0 + s.x, y - 14, s.w, 19), 3, alpha(Theme.violet, 0.45));
    }
    try l.rect(Rect.init(x0 + try t.caretX(hebrew, first.range(), 41, body), y - 14, 1.5, 19), Theme.cyan);
    try t.drawLines(l, a.x + 18, a.w - 36, y, 19, hebrew, lines[0..n], body, Theme.text, .start);
    try l.popClip();

    // Code.
    const c = Rect.init(24, 418, 460, 116);
    try glass.inset(l, c, 8, alpha(Theme.backdrop, 0.9), Theme.cyan);
    const mono = text.Style{ .size = 13, .mono = true };
    n = try t.wrap(code, mono, c.w, &lines);
    try t.drawLines(l, c.x + 14, c.w - 28, c.y + 26, 22, code, lines[0..n], mono, Theme.text, .left);

    // Shapes.
    const b = Rect.init(504, 72, 472, 240);
    try glass.panel(l, b, glass.RADIUS, alpha(Theme.surface_raised, 0.86), Theme.cyan, 8);
    try l.roundRectEx(Rect.init(524, 92, 90, 60), .{ 24, 4, 24, 4 }, Theme.violet);
    try l.outline(Rect.init(630, 92, 90, 60), 14, 2, Theme.cyan);
    try l.gradient(Rect.init(736, 92, 90, 60), 10, Theme.violet_hot, Theme.cyan, .diagonal);
    try l.radial(Rect.init(842, 82, 114, 80), alpha(Theme.amber, 0.9), alpha(Theme.amber, 0));
    try l.triangle(.{ .x = 530, .y = 222 }, .{ .x = 570, .y = 168 }, .{ .x = 612, .y = 214 }, Theme.mint);
    try l.circle(660, 194, 22.5, Theme.danger);
    try l.arc(724, 194, 20, -1.57, 2.6, 4, Theme.cyan);
    var wave: [120]canvas.Vec2 = undefined;
    for (&wave, 0..) |*pt, i| {
        const x: f32 = @floatFromInt(i);
        pt.* = .{ .x = 766 + x * 1.6, .y = 194 + @sin(x * 0.13) * 20 * (1 - x / 160) + @sin(x * 1.7) * 3 };
    }
    try l.polyline(&wave, 1.5, alpha(Theme.mint, 0.9));
    try l.line(766, 224, 956, 224, 1, Theme.stroke);
    try l.line(524, 236, 956, 232, 0.5, Theme.text);
    try l.image(p.photo, Rect.init(524, 246, 84, 56), .{ .radius = 10 });
    try l.image(p.logo, Rect.init(620, 250, 48, 48), .{});
    try l.image(p.photo, Rect.init(680, 246, 56, 56), .{ .radius = 28, .u0 = 0.55, .u1 = 1, .v1 = 0.6, .tint = .{ 1, 0.8, 0.8, 0.8 } });
    // A clip in a round clip, in a fading group.
    try l.pushAlpha(0.6);
    try l.pushRoundClip(Rect.init(750, 246, 96, 56), 16);
    try l.rect(Rect.init(740, 240, 200, 80), Theme.violet);
    try l.pushClip(Rect.init(760, 256, 60, 100));
    try l.rect(Rect.init(740, 240, 200, 80), Theme.amber);
    try l.popClip();
    try l.popClip();
    try l.popAlpha();
    try l.shadow(Rect.init(870, 256, 70, 34), 8, 10, 0, 4, .{ 0, 0, 0, 0.8 });
    try l.roundRect(Rect.init(870, 256, 70, 34), 8, Theme.surface_high);

    // Controls.
    const d = Rect.init(504, 328, 472, 206);
    try glass.panel(l, d, glass.RADIUS, Theme.surface, Theme.violet, 8);
    const names = [_][]const u8{ "Idle", "Hover", "Pressed", "Off" };
    for ([_]glass.Interaction{ .idle, .hover, .pressed, .disabled }, names, 0..) |state, name, i| {
        const r = Rect.init(524 + 112 * @as(f32, @floatFromInt(i)), 348, 98, 34);
        try glass.button(l, r, 9, canvas.mix(Theme.violet, Theme.surface_high, 0.45), state);
        try t.label(l, r, name, .{ .weight = .medium }, if (state == .disabled) Theme.text_muted else Theme.text, .center);
    }
    try glass.inset(l, Rect.init(524, 398, 260, 34), 8, alpha(Theme.canvas, 0.9), Theme.cyan);
    try glass.focusRing(l, Rect.init(524, 398, 260, 34), 8);
    try t.label(l, Rect.init(536, 398, 236, 34), "A label far too long for its small field here", .{}, Theme.text, .start);
    try t.label(l, Rect.init(800, 398, 156, 34), "תווית ארוכה מדי לשדה הקטן שלה", .{}, Theme.text, .start);
    for ([_]canvas.Color{ Theme.mint, Theme.amber, Theme.danger, Theme.cyan }, [_][]const u8{ "ready", "loading", "error", "GPU 12.4 GB" }, 0..) |col, s, i| {
        const r = Rect.init(524 + 108 * @as(f32, @floatFromInt(i)), 452, 98, 22);
        try glass.badge(l, r, col);
        try t.label(l, r, s, .{ .size = 11.5, .weight = .medium }, canvas.mix(col, Theme.text, 0.35), .center);
    }
    try l.roundRect(Rect.init(524, 498, 432, 6), 3, alpha(Theme.canvas, 1));
    try l.gradient(Rect.init(524, 498, 290, 6), 3, Theme.violet, Theme.cyan, .right);
    try l.glow(Rect.init(524, 498, 290, 6), 3, 8, alpha(Theme.cyan, 0.4));

    // Sizes: sharp at each.
    var x: f32 = 24;
    for ([_]f32{ 9, 11, 13, 16, 21, 28, 40, 64 }) |s| {
        x += 18 + try t.draw(l, x, 620, "Ag", .{ .size = s }, Theme.text);
    }
    _ = try t.draw(l, x + 8, 620, "🦊", .{ .size = 48 }, Theme.text);
    _ = try t.draw(l, x + 90, 620, "שָׁלוֹם e\u{301}a\u{308}o\u{303}", .{ .size = 30 }, Theme.text);
}
