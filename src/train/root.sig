//! Training of language models, of the picture model Z-Image and of the film
//! models Wan, on an NVIDIA card or the processor. `run.sig`,
//! `picture_run.sig` and `film_run.sig` hold the whole job,
//! `tools/train_engine.sig` is the program around it.
pub const matrix = @import("matrix.sig");
pub const model = @import("model.sig");
pub const ahead = @import("ahead.sig");
pub const ahead_file = @import("ahead_file.sig");
pub const eyes = @import("eyes.sig");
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
pub const practise = @import("practise.sig");
pub const run_parts = @import("run_parts.sig");
pub const together = @import("together.sig");
pub const card = @import("card.sig");
pub const card_kernels = @import("card_kernels.sig");
pub const card_teams = @import("card_teams.sig");
pub const card_model = @import("card_model.sig");
pub const card_test = @import("card_test.sig");
pub const cards = @import("cards.sig");
pub const cards_test = @import("cards_test.sig");
/// Pictures in rows with words. Its tests are run through picture_root.sig.
pub const sights = @import("sights.sig");
/// Pictures instead of texts. Its tests are run through picture_root.sig.
pub const picture_run = @import("picture_run.sig");
pub const picture_coder = @import("picture_coder.sig");
/// Clips instead of texts. Its tests are run through film_root.sig.
pub const film_run = @import("film_run.sig");
pub const film_coder = @import("film_coder.sig");
pub const film_model = @import("film_model.sig");
pub const film_load = @import("film_load.sig");
pub const film_card = @import("film_card.sig");
pub const film_card_test = @import("film_card_test.sig");
/// Recordings instead of texts, for a voice.
pub const speech_model = @import("speech_model.sig");
pub const speech_prepare = @import("speech_prepare.sig");
pub const speech_run = @import("speech_run.sig");
pub const speech_sample = @import("speech_sample.sig");
/// The same for VoxCPM2.
pub const speech_flow = @import("speech_flow.sig");
pub const speech_flow_prepare = @import("speech_flow_prepare.sig");
pub const speech_flow_run = @import("speech_flow_run.sig");

test {
    _ = matrix;
    _ = ahead;
    _ = ahead_file;
    _ = @import("ahead_run.sig");
    _ = practise;
    _ = eyes;
    _ = @import("delta.sig");
    _ = @import("experts.sig");
    _ = @import("pieces.sig");
    _ = random;
    _ = memory;
    _ = files;
    _ = checkpoint;
    _ = @import("saver.sig");
    _ = watch;
    _ = load;
    _ = @import("starts.sig");
    _ = @import("prefer.sig");
    _ = @import("pairs.sig");
    _ = @import("decision.sig");
    _ = @import("rewards.sig");
    _ = run_parts;
    _ = together;
    _ = @import("reinforce.sig");
    _ = @import("answers.sig");
    _ = @import("drafter.sig");
    _ = @import("events.sig");
    _ = rows;
    _ = run;
    _ = words;
    _ = json;
    _ = jinja;
    _ = optimizer;
    _ = @import("model_test.sig");
    _ = card_test;
    _ = cards;
    _ = cards_test;
    _ = speech_model;
    _ = speech_prepare;
    _ = speech_run;
    _ = speech_sample;
    _ = speech_flow;
    _ = speech_flow_prepare;
    _ = speech_flow_run;
}
