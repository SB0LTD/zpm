//! Rich text for chat messages: Markdown that may still be arriving, its
//! layout, code colours, formulas, differences between texts, HTML for the
//! clipboard, and `view`, which draws a message with the kit's text and
//! canvas. Everything but `view` stands on its own and draws nothing.

pub const markdown = @import("markdown.sig");
pub const document = @import("document.sig");
pub const highlight = @import("highlight.sig");
pub const math = @import("math.sig");
pub const signs = @import("signs.sig");
pub const html = @import("html.sig");
pub const diff = @import("diff.sig");
pub const view = @import("view.sig");

test {
    _ = markdown;
    _ = document;
    _ = highlight;
    _ = math;
    _ = signs;
    _ = html;
    _ = diff;
    _ = view;
}
