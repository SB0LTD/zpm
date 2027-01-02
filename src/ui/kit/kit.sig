//! zpm's interface kit, the base under its widgets: drawing (canvas and its
//! two back ends), the glass look, Unicode text and input events. One
//! module, `ui_kit`; platform/app_window.sig shows it in a window.

pub const canvas = @import("canvas.sig");
pub const canvas_soft = @import("canvas_soft.sig");
pub const canvas_gl = @import("canvas_gl.sig");
pub const glass = @import("glass.sig");
pub const text = @import("text.sig");
pub const input = @import("input.sig");
pub const unicode = @import("unicode.sig");
/// Only on a Mac.
pub const emoji_mac = @import("emoji_mac.sig");
pub const demo_page = @import("demo_page.sig");
pub const widgets = @import("widgets/widgets.sig");
pub const rich = @import("rich/root.sig");

/// The terms of what is bundled with the kit; show them in the program.
pub const Licence = struct { name: []const u8, what: []const u8, terms: []const u8 };
pub const licences = [_]Licence{
    .{ .name = "Inter", .what = "Interface font. SIL Open Font License 1.1", .terms = @embedFile("assets/fonts/OFL-Inter.txt") },
    .{ .name = "Rubik", .what = "Hebrew font. SIL Open Font License 1.1", .terms = @embedFile("assets/fonts/OFL-Rubik.txt") },
    .{ .name = "Source Code Pro", .what = "Code font. SIL Open Font License 1.1", .terms = @embedFile("assets/fonts/OFL-SourceCodePro.txt") },
    .{ .name = "Noto Emoji", .what = "Colour emoji. Apache License 2.0", .terms = @embedFile("assets/emoji/LICENSE-noto-emoji.txt") },
};

test {
    _ = canvas;
    _ = canvas_soft;
    _ = canvas_gl;
    _ = glass;
    _ = text;
    _ = input;
    _ = unicode;
    _ = @import("bidi.sig");
    _ = @import("raster.sig");
    _ = @import("face.sig");
    _ = @import("kit_test.sig");
    _ = widgets;
    _ = rich;
}
