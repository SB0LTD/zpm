//! Training of picture models: what is there so far.
//!
//!   picture_rows     rows, sizes, the order of the steps
//!   picture_prepare  latents and captions, worked out once
//!   picture_coder    the models of Z-Image that do it
const std = @import("std");
pub const rows = @import("picture_rows.sig");
pub const prepare = @import("picture_prepare.sig");
pub const coder = @import("picture_coder.sig");
pub const memory = @import("memory.sig");
pub const files = @import("files.sig");

test {
    _ = rows;
    _ = prepare;
    _ = coder;
    // Needs the real models and a card to run; here it is only compiled.
    std.testing.refAllDecls(coder.Coder);
}
