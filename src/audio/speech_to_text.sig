//! Speech to text: Whisper on the CPU; src/sound/whisper.sig has its network
//! for the graphics card, which `Transcriber` takes as well.
//! Needs the modules `dense`, `task_pool` and `wav_read`.
pub const sound = @import("sound_in.sig");
pub const model = @import("whisper/model.sig");
pub const transcribe = @import("whisper/transcribe.sig");
pub const mel = @import("whisper/mel.sig");
pub const File = model.File;
pub const Model = model.Model;
pub const Cancel = model.Cancel;
pub const Transcriber = transcribe.Transcriber;

test {
    _ = sound;
    _ = mel;
    _ = transcribe;
    _ = @import("whisper/words.sig");
}
