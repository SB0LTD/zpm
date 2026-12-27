//! Datasets and data recipes for the studio: reading and writing table files
//! of any size, putting them into training form, and recipes that make or
//! change datasets step by step. No heap; see each file for its own rules.
pub const source = @import("source.sig");
pub const when = @import("when.sig");
pub const rows = @import("rows.sig");
pub const codec = @import("codec.sig");
pub const parquet = @import("parquet.sig");
pub const dataset = @import("dataset.sig");
pub const ops = @import("ops.sig");
pub const writer = @import("writer.sig");
pub const training = @import("training.sig");
pub const template = @import("template.sig");
pub const steps = @import("steps.sig");
pub const recipe = @import("recipe.sig");
pub const sample = @import("sample.sig");
pub const people = @import("people.sig");
pub const checks = @import("checks.sig");
pub const validate = @import("validate.sig");
pub const runner = @import("runner.sig");
pub const sources = @import("sources.sig");
pub const tool_servers = @import("tool_servers.sig");
pub const starters = @import("starters.sig");
pub const library = @import("library.sig");

test {
    _ = source;
    _ = when;
    _ = rows;
    _ = codec;
    _ = parquet;
    _ = @import("parquet_test.sig");
    _ = dataset;
    _ = ops;
    _ = writer;
    _ = training;
    _ = template;
    _ = steps;
    _ = recipe;
    _ = sample;
    _ = people;
    _ = checks;
    _ = validate;
    _ = runner;
    _ = @import("runner_test.sig");
    _ = sources;
    _ = @import("net_test.sig");
    _ = tool_servers;
    _ = starters;
    _ = library;
}
