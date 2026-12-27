//! Characters to talk with: cards, lorebooks, personas, placeholders, the
//! prompt for one or for a group, and who speaks next. Text only; nothing in
//! a card can act, open or fetch.
pub const card = @import("card.sig");
pub const pattern = @import("pattern.sig");
pub const macros = @import("macros.sig");
pub const lorebook = @import("lorebook.sig");
pub const persona = @import("persona.sig");
pub const group = @import("group.sig");
pub const prompt = @import("prompt.sig");
pub const library = @import("library.sig");

test {
    _ = card;
    _ = pattern;
    _ = macros;
    _ = lorebook;
    _ = persona;
    _ = group;
    _ = prompt;
    _ = library;
}
