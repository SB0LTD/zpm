//! All film parts together, for their tests, with the parts of picture runs
//! that they share.
const std = @import("std");
const coder = @import("film_coder.sig");
const load = @import("film_load.sig");
const run = @import("film_run.sig");

test {
    _ = coder;
    _ = load;
    _ = run;
    _ = @import("film_model_test.sig");
    _ = @import("film_card_test.sig");
    _ = @import("film_prepare.sig");
    _ = @import("picture_rows.sig");
    _ = @import("picture_prepare.sig");
    _ = @import("picture_load.sig");
    _ = @import("picture_flow.sig");
    _ = @import("picture_model_test.sig");
    _ = @import("picture_card_test.sig");
    _ = @import("card_test.sig");
    _ = @import("files.sig");
    // These need the real files to run; here they are only compiled.
    std.testing.refAllDecls(coder.Coder);
    std.testing.refAllDecls(load);
    std.testing.refAllDecls(run.Run(coder.Coder));
}
