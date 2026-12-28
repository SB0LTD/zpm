//! Speech with any voice, music, recordings in another voice, recordings
//! taken apart, made-up scenes and sounds, songs sung by another voice, and
//! recordings in a voice that was trained with RVC (MIT), on an NVIDIA card: VoxCPM2 (Apache-2.0), ACE-Step 1.5 (MIT), Chatterbox's
//! speech and converter (MIT), Kim's Mel-Band RoFormer (MIT),
//! Mini-BS-RoFormer (MIT), Dasheng-AudioGen (Apache-2.0), SoulX-Singer
//! (Apache-2.0) and Habibi-TTS (CC BY-NC-SA 4.0). On the processor:
//! ZONOS3-Mini (Apache-2.0), speech with eight feelings.
//!
//!   speaker   all of it together: files, voices, pieces of a text
//!   voice     the networks that turn text into latents of sound
//!   network   their common layer, matrices of 16 and 8 bits, loading
//!   coder     latents to sound and back
//!   brain     the diffusion's times
//!   text      pieces, descriptions, changed words
//!   script    who speaks which line
//!   delivery  speed and pitch of finished sound
//!   lora      files with changes to the networks
//!   pth       PyTorch's files, read without running them
//!   cards     our kernels beside those of src/image_gen
//!   music/    songs: musician puts planner, painter and stereo together
//!   voices/   a recording in another voice: converter puts all together;
//!             a text said by a voice, with intensity: speech does
//!   stems/    a recording's parts, as voice and drums: separator does it all
//!   scene/    a scene or a sound from its description: scenes does it all
//!   singing/  a song sung by another voice: singer does it all
//!   rvc/      a recording in a voice's file of RVC: changer does it all
//!   feelings/ a text said with feelings: actor does it all; finder makes
//!             the directions of the feelings from recordings
//!   dialect/  a text in a dialect of Arabic: dialects does it all
const std = @import("std");
pub const speaker = @import("speaker.sig");
pub const musician = @import("music/musician.sig");
pub const converter = @import("voices/converter.sig");
pub const speech = @import("voices/speech.sig");
pub const separator = @import("stems/separator.sig");
pub const scenes = @import("scene/scenes.sig");
pub const singer = @import("singing/singer.sig");
pub const changer = @import("rvc/changer.sig");
pub const actor = @import("feelings/actor.sig");
pub const finder = @import("feelings/finder.sig");
pub const dialects = @import("dialect/dialects.sig");
pub const words = @import("music/words.sig");
pub const qwen = @import("music/qwen.sig");
pub const voice = @import("voice.sig");
pub const network = @import("network.sig");
pub const coder = @import("coder.sig");
pub const brain = @import("brain.sig");
pub const text = @import("text.sig");
pub const script = @import("script.sig");
pub const delivery = @import("delivery.sig");
pub const lora = @import("lora.sig");
pub const pth = @import("pth.sig");
pub const tokens = @import("tokens.sig");
pub const kernels = @import("kernels.sig");
pub const cards = @import("cards.sig");
pub const sound_in = @import("sound_in");
pub const gen = @import("image_gen");

test {
    _ = brain;
    _ = text;
    _ = script;
    _ = delivery;
    _ = lora;
    _ = pth;
    _ = tokens;
    _ = coder;
    _ = @import("tests.sig");
    _ = musician;
    _ = musician.planner;
    _ = musician.painter;
    _ = musician.stereo;
    _ = musician.path;
    _ = words;
    _ = qwen;
    _ = converter;
    _ = converter.ears;
    _ = converter.listener;
    _ = converter.likeness;
    _ = converter.flow;
    _ = converter.throat;
    _ = converter.nobody;
    _ = @import("voices/hand.sig");
    _ = speech;
    _ = speech.teller;
    _ = speech.letters;
    _ = speech.impression;
    _ = separator;
    _ = separator.waves;
    _ = separator.former;
    _ = scenes;
    _ = scenes.files;
    _ = scenes.reader;
    _ = scenes.painter;
    _ = scenes.sounder;
    _ = singer;
    _ = singer.files;
    _ = singer.rows;
    _ = singer.pitch;
    _ = singer.content;
    _ = singer.painter;
    _ = singer.sounder;
    _ = changer;
    _ = changer.files;
    _ = changer.said;
    _ = changer.way;
    _ = changer.throat;
    _ = changer.index;
    _ = actor;
    _ = actor.numbers;
    _ = actor.letters;
    _ = actor.thinker;
    _ = actor.chooser;
    _ = actor.sounder;
    _ = actor.impression;
    _ = actor.feelings;
    _ = finder;
    _ = dialects;
    _ = dialects.letters;
    _ = dialects.painter;
    _ = dialects.sounder;
}
