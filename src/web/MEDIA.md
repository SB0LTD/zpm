# Camera, microphone and sound of pages: the wire

Status: the engine's side is written (wire.sig version 2, client.sig, sound.sig,
hear.sig, sound.js, tools/web_engine.sig). What it changed in the proposal is
under "Changes and answers of the engine" at the end; where the two differ, that
part holds.

## What there was before

- Microphone and camera: nothing. `navigator.mediaDevices` does not exist.
- Sound: nothing is heard. `AudioContext` and `<audio>` take their calls;
  `play()` and `decodeAudioData()` are refused, and the console says so once.
- The app has WASAPI in and out (src/platform/audio_win32.sig: 16 bit, any
  rate, 200 ms of room for playing, 500 ms for recording). It reads films with
  Media Foundation. A camera is the same reader over another source; that part
  is not written.
- `isSecureContext` is always true in web.js.

## Who does what

| Engine (page process) | App |
|---|---|
| The JavaScript objects, tracks, constraints | The question, the rules, the marks in the tab, the settings |
| Turning samples into other rates, mixing, WebAudio, volume | Opening and closing devices |
| Decoding sound files, writing recordings | Playing one stream of samples for each page, mute |

The page process gets no device and no new right.

**Sound files of the web are decoded in the page process, never by the app.**
The page process may do nothing, so a harmful file gains nothing there; Media
Foundation in the app would read it with all rights of the user. That needs
decoders in Sig: WAV and MP3 first; FLAC, Vorbis, Opus and AAC later.
`canPlayType` and `decodeAudioData` stay honest about what is missing. Video
files are not part of this.

## Messages

Added at the end of the unions. Texts and samples as `[]const u8`, numbers as
in the rest of wire.sig. Both sides are built together; `version` goes to 2.

```
// Up, from the page
/// getUserMedia. `w`, `h`, `fps`: what it would like, 0: no matter.
media_ask: struct { id: u32, mic: bool, camera: bool, w: u32, h: u32, fps: u32, mic_id: []const u8, camera_id: []const u8 },
/// The page waits no longer (its document is gone).
media_drop: struct { id: u32 },
/// A track was stopped.
media_stop: struct { stream: u32 },
/// How far it has read, 4 times a second for each microphone.
media_got: struct { stream: u32, time: u64 },
/// The page is done with a picture's slot.
picture_done: struct { stream: u32, slot: u8 },
/// enumerateDevices
media_list: struct { id: u32 },
/// It wants to be heard. Twice does no harm.
sound_open: struct {},
/// 48000 a second, two channels, i16, interleaved; whole frames.
sound: struct { samples: []const u8 },
sound_end: struct {},

// Down, from the app
/// The answer to media_ask. A stream of 0: not that kind. `memory`, `size`:
/// see Pictures; 0 without a camera.
media_given: struct { id: u32, why: MediaWhy, mic: u32, camera: u32, w: u32, h: u32, fps: u32, mic_name: []const u8, camera_name: []const u8, memory: u64, size: u64 },
/// 48000 a second, one channel, i16. `time`: of the first sample.
media_sound: struct { stream: u32, time: u64, samples: []const u8 },
media_picture: struct { stream: u32, slot: u8, time: u64 },
/// The device is gone, or the user stopped it: `ended` on its track.
media_ended: struct { stream: u32, why: MediaWhy },
/// `items`: Device after Device. Names are empty until the page was given
/// that kind once.
media_devices: struct { id: u32, items: []const u8 },
/// `on` false: not yet, nobody has clicked in the page, or it is over.
/// `played`: frames heard since sound_open. `room`: frames it may send now.
/// `late`: microseconds from writing to hearing.
sound_need: struct { on: bool, played: u64, room: u32, late: u32 },

pub const MediaWhy = enum(u8) { given, denied, none, busy, off, stopped };
pub const Device = struct { camera: bool, id: []const u8, name: []const u8 };
```

`why` in JavaScript: denied and off are `NotAllowedError`, none is
`NotFoundError`, busy is `NotReadableError`. stopped only comes in
`media_ended`. A wish that no device meets is no error: the nearest is given,
and the engine judges `exact` itself (`OverconstrainedError`, then
`media_stop`).

Stream numbers are never used twice in a process. A message with an unknown
number is dropped without a word: the two sides may cross.

## Sizes and times

- **Time** is QueryPerformanceCounter in microseconds. It is the same clock in
  both processes, so the engine can set it against `performance.now()`.
- **Microphone:** 20 ms a message (1920 bytes), 96 KB a second, over the pipe.
  If `media_got` is more than 2 s behind, the app drops the oldest samples and
  goes on; the gap shows in `time`.
- **Pictures** go through shared memory, not the pipe. One section, made by the
  app when a camera starts and duplicated into the page process for reading
  only; `memory` is the handle there. The page maps it, and closes it when the
  stream ends. Three slots, each `w * h * 4` bytes, from the top, no gaps
  between rows, blue, green, red, 255. At most 1920 by 1080 and 30 a second
  (24.9 MB of section); 640 by 480 when the page has no wish. If no slot is
  free, the app drops the picture. All slots are free again when the stream
  ends.
- **Playing:** the app pulls. `sound_need` comes about every 10 ms while the
  page is heard; the engine sends at most `room` frames. The app holds 100 ms.
  What comes beyond `room` is dropped. If the page sends too little there is
  silence, and `played` does not count it. `AudioContext.currentTime` follows
  `played`; `outputLatency` is `late`.
- 100 ms do not cover a long script (5 s are allowed). Mixing on a thread of
  its own in the page process would; that is the engine's choice.

## What client.sig needs

`poll` runs on the UI thread, once a frame: too seldom for sound. So:

- `Options.sound: ?*const fn (ctx: ?*anyopaque, up: wire.Up) void`, called on
  the reader's thread for `sound_open`, `sound`, `sound_end`, `media_got` and
  `picture_done`. These do not go into the queue for `poll`. The texts are good
  only during the call.
- `send` is called from the app's sound and camera threads as well. `put` has a
  lock, but `stop` takes the queues away: the app ends its threads for the page
  before it calls `stop`. The same holds when the page ends by itself; `running`
  stays true until `stop`.
- `share(c, section: Handle, size) ?u64`: duplicates a section into the page
  process, for reading only.

## What is refused, and where

The engine, before it asks:
- `navigator.mediaDevices` exists only when `isSecureContext` is really true:
  https, localhost, 127.0.0.1 and [::1]. So `isSecureContext` has to be real.
- Frames of another site do not get it (there is no `allow` attribute yet).
- One `media_ask` at a time; the next ones wait.

The app, whatever the engine says:
- It judges the address of the tab as it knows it, never one from a message.
- The setting "Block", or a rule for the site: `off`, without a question.
- While a model works in the tab: `denied`. A model can neither ask for it nor
  press the answer; the card is not part of the page.
- Pages from a chat (canvas) and views of servers: `denied`, with the reason in
  their console. They have no site that a rule could name.
- After a No: `denied` without a question until the page is loaded anew.
- Windows' privacy settings: `denied`; the user is shown where to allow it.
- Sound before the first click or key of the user in the page: `sound_need`
  with `on` false. `play()` is then refused with `NotAllowedError`, and an
  `AudioContext` is `suspended`. After the click `on` is true and it goes on.
- A picture or sound message for a stream that was stopped.

A new `load`, or the end of the process, ends all streams on both sides. No
messages are needed for that.

## What the user sees

- The question: "Let one.example use the microphone?" with Allow once, Always
  on this site, and No. Camera and microphone together are one question.
- While it is on: a red mark in the tab, and a line above the page with Stop.
  If the panel is closed, the mark is in the title of the window.
- Settings, Browser: Ask or Block, and the sites with a rule of their own, for
  camera and microphone apart. "About this site" shows the same.
- A tab that is heard has a loudspeaker, which mutes it. The app then throws
  the samples away and goes on counting `played`.
- A tab that records or is heard does not fall asleep after five minutes.

## MediaRecorder

The engine writes the recording itself. At first `audio/wav`, which needs no
codec; `isTypeSupported` says no to the rest, and with no type given the
recording says truthfully that it is `audio/wav`. Pages that insist on
`audio/webm` or on video will not work yet. Opus in WebM, or MP4 written by the
app from raw pictures and samples, would be a later step with messages of its
own.

## In which order

1. Microphone: the question, rules and marks; `getUserMedia({ audio })`,
   a microphone as a source in WebAudio, `MediaRecorder` with WAV.
2. Sound out: `sound_*`, WebAudio, `<audio>` with WAV and MP3, mute.
3. Camera: `getUserMedia({ video })`, `<video srcObject>`, drawing it on a
   canvas.

For tests the app gets stand-ins instead of devices (a tone, a picture that
changes, and a sink that counts frames), so that no real microphone or camera is
opened. The engine's own tests can put the messages in by hand.

## Changes and answers of the engine

1. **Mixing beside the script:** yes. The thread that reads the pipe mixes when
   `sound_need` comes, while scripts run. 100 ms in the app are enough.
2. **Slots:** each picture is copied when its message is handled, and
   `picture_done` follows at once. Two slots are enough; three do no harm.
3. **Forms:** WAV and MP3 are the right start. `canPlayType` and
   `decodeAudioData` say no to the rest.
4. **Echo:** yes, `echoCancellation: false` is said, and `exact: true` for it is
   an `OverconstrainedError`.

What is different or more exact than above:

- The engine sends min(`room`, 4800 - (sent - `played`)) frames, since a
  `sound_need` can cross with samples on their way.
- `sound_need` may stay away when nothing in it changed.
- After `sound_open` the app answers at once with a `sound_need`, also when `on`
  is false: `play()` and `AudioContext` wait for that answer.
- `media_got` comes four times a second for each microphone, also when nothing
  new was read, and also while a script runs, as long as samples come.
- `AudioContext.currentTime` follows the frames mixed, not `played`; `played`
  is only used to know what is on its way. `outputLatency` is `late` and what
  waits in the app.
- `sound_open` and `sound_end` can come more than once for a document: the page
  says the end 5 s after the last sound. `played` begins at 0 with each
  `sound_open`.
- An answer that nobody waits for any more is answered with `media_stop` for its
  streams. A `load` while the page waits brings `media_drop`, and `sound_end` if
  it was heard. No `media_ask` or `media_list` is sent for a document that is
  already being replaced.
- After each `media_given` the page asks `media_list` once, for the numbers of
  the devices it got.
- `wire.What` has `media` at the end: a sound file. It is fetched like a picture
  (another site need not agree); with the attribute `crossorigin` it comes as a
  `fetch` instead.
- `Options.sound` is called with the `ctx` of `wake`; its five messages neither
  go into the queue nor call `wake`.
