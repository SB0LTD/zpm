//! Clips from words and a first picture, on an NVIDIA card: Wan 2.2 TI2V 5B
//! (Apache-2.0), and Wan 2.1 VACE 1.3B (Apache-2.0), which follows a film or
//! shows what is on some pictures, and UniVerse-1 (Apache-2.0), which makes the
//! sound along with the clip. It works on the card with image_gen's device and kernels.
//!
//!   text         the prompt's pieces and UMT5, which reads them
//!   transformer  the clip model
//!   vae          latents to pictures and back, over time
//!   schedule     steps and solvers
//!   files        the model's files, and changes to it (FastWan's LoRA)
//!   lora         changes from the user's LoRA files
//!   movie        MP4 files, by the encoder that Windows or macOS has
//!   reel         films to pictures, by the decoders of Windows or macOS
//!   convert      the files of UniVerse-1 made small
//!   joint        its second row of layers, which makes the sound
//!   lyrics       what is said in a clip
//!   sound        latents to sound
//!   here         matrices that the processor works with
//!   pipeline     all of it together
pub const gen = @import("image_gen");
pub const files = @import("files.sig");
pub const text = @import("text.sig");
pub const transformer = @import("transformer.sig");
pub const vae = @import("vae.sig");
pub const schedule = @import("schedule.sig");
pub const lora = @import("lora.sig");
pub const movie = @import("movie.sig");
pub const reel = @import("reel.sig");
pub const convert = @import("convert.sig");
pub const joint = @import("joint.sig");
pub const lyrics = @import("lyrics.sig");
pub const sound = @import("sound.sig");
pub const here = @import("here.sig");
pub const pipeline = @import("pipeline.sig");

test {
    _ = files;
    _ = text;
    _ = transformer;
    _ = vae;
    _ = schedule;
    _ = lora;
    _ = movie;
    _ = reel;
    _ = convert;
    _ = joint;
    _ = lyrics;
    _ = sound;
    _ = here;
    _ = pipeline;
}
