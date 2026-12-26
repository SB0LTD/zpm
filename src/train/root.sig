//! Training of language models on the CPU. `run.sig` holds the whole job,
//! `tools/train_engine.sig` is the program around it.
pub const matrix = @import("matrix.sig");
pub const model = @import("model.sig");
pub const random = @import("random.sig");
pub const optimizer = @import("optimizer.sig");
pub const jinja = @import("jinja.sig");
pub const json = @import("json.sig");
pub const words = @import("words.sig");
pub const files = @import("files.sig");
pub const memory = @import("memory.sig");
pub const checkpoint = @import("checkpoint.sig");
pub const watch = @import("watch.sig");
pub const load = @import("load.sig");
pub const rows = @import("rows.sig");
pub const run = @import("run.sig");

test {
    _ = matrix;
    _ = random;
    _ = memory;
    _ = files;
    _ = checkpoint;
    _ = watch;
    _ = load;
    _ = rows;
    _ = run;
    _ = words;
    _ = json;
    _ = jinja;
    _ = optimizer;
    _ = @import("model_test.sig");
}
