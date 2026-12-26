//! The picture model that learns, until it joins the rest of the engine.
//!
//!   picture_model  the way there and back
//!   picture_load   the model from its file, new adapters
const std = @import("std");
pub const model = @import("picture_model.sig");
pub const load = @import("picture_load.sig");
pub const memory = @import("memory.sig");
pub const files = @import("files.sig");
pub const random = @import("random.sig");

test {
    _ = @import("picture_model_test.sig");
    // Needs the real file to run; here it is only compiled.
    std.testing.refAllDecls(load);
}
