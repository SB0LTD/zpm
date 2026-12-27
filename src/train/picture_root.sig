//! All picture parts together, for their tests and checks.
const std = @import("std");
pub const rows = @import("picture_rows.sig");
pub const prepare = @import("picture_prepare.sig");
pub const coder = @import("picture_coder.sig");
pub const model = @import("picture_model.sig");
pub const load = @import("picture_load.sig");
pub const flow = @import("picture_flow.sig");
pub const sample = @import("picture_sample.sig");
pub const run = @import("picture_run.sig");
pub const card = @import("card.sig");
pub const kernels = @import("card_kernels.sig");
pub const card_test = @import("card_test.sig");
pub const optimizer = @import("optimizer.sig");
pub const picture_card = @import("picture_card.sig");
pub const picture_card_test = @import("picture_card_test.sig");
pub const memory = @import("memory.sig");
pub const files = @import("files.sig");
pub const random = @import("random.sig");
pub const sights = @import("sights.sig");

test {
    _ = rows;
    _ = prepare;
    _ = coder;
    _ = flow;
    _ = @import("picture_model_test.sig");
    _ = picture_card_test;
    _ = sights;
    _ = load;
    _ = sample;
    _ = run;
    _ = @import("matrix.sig");
    // These need the real files to run; here they are only compiled.
    std.testing.refAllDecls(coder.Coder);
    std.testing.refAllDecls(load);
    std.testing.refAllDecls(sights.Sights);
    std.testing.refAllDecls(run.Run(coder.Coder));
    std.testing.refAllDecls(coder.Coder.Painter);
}
