//! What a media engine (pictures, video, speech) and the app that starts it
//! say to each other: JSON lines, UTF-8, one object a line, at most 1 MiB.
//! The words and rules are in sbai/docs/ui/MEDIA.md. Both sides use this
//! file, so they can not drift apart.
//!
//! An engine describes itself in a small file beside its program,
//! "NAME.media.json" (`Manifest`): the app offers what stands there and
//! nothing else.
const std = @import("std");
const json = @import("json_pull");
pub const shape = @import("json_shape");
pub const Room = shape.Room;
const List = shape.List;

pub const version = 1;
pub const max_line = 1 << 20;

pub const Task = enum { image, video, speech, transcribe, music, convert, separate, edit_speech };

/// Ways to make a picture; for a film `create`, and `transform`: the source, a
/// folder of pictures with `fps` a second, gets another look and keeps its
/// movement. Other tasks have `create` only. The last two look at the source:
/// `cutout` gives it back with what is behind the thing in front transparent; `mask` gives a picture as large as the source, white
/// where the things are that the prompt names ("sofa, red lamp:2": at most
/// two of its places), or none when nothing was found.
pub const Workflow = enum { create, edit, transform, inpaint, extend, upscale, reference, cutout, mask };

/// Ways to make music; `again`: the ranges of a source anew.
pub const MusicWay = enum { song, effect, again, extend, cover };
/// A part of a sound, in ms.
pub const Range = struct { from: u64 = 0, to: u64 = 0 };
/// One of several speakers of a text: a voice of the manifest, or a
/// recording to copy. Nothing: any voice.
pub const Speaker = struct { voice: []const u8 = "", voice_file: []const u8 = "", voice_text: []const u8 = "" };
/// With which feeling a text is spoken, in the words of a sound engine whose
/// model says `feelings`.
pub const Feeling = struct {
    way: Way = .mixer,
    // `mixer`: how much of each, 0 to 1. More than 1 of all is shared out.
    happy: f64 = 0,
    angry: f64 = 0,
    sad: f64 = 0,
    afraid: f64 = 0,
    disgusted: f64 = 0,
    melancholic: f64 = 0,
    surprised: f64 = 0,
    calm: f64 = 0,
    /// How strongly, 0 to 1.
    strength: f64 = usual_strength,
    /// `text`: words that say it or are said so; "": the text that is spoken.
    text: []const u8 = "",
    /// `recording`: a WAV file of somebody who speaks so.
    file: []const u8 = "",

    pub const Way = enum { mixer, text, recording };
    pub const usual_strength = 0.7;
    pub const step = 0.05;
    pub const names = [_][]const u8{ "happy", "angry", "sad", "afraid", "disgusted", "melancholic", "surprised", "calm" };
    pub const Mix = [names.len]f64;

    /// In the order of `names`.
    pub fn mix(f: *const Feeling) Mix {
        var out: Mix = undefined;
        inline for (names, &out) |name, *x| x.* = @field(f, name);
        return out;
    }
    pub fn set(f: *Feeling, m: *const Mix) void {
        inline for (names, m) |name, x| @field(f, name) = x;
    }
    /// It changes nothing.
    pub fn none(f: *const Feeling) bool {
        if (f.strength == 0) return true;
        if (f.way != .mixer) return false;
        for (f.mix()) |x| if (x != 0) return false;
        return true;
    }
    /// Null: it can be used.
    pub fn problem(f: *const Feeling) ?[]const u8 {
        for (f.mix()) |x| if (!(x >= 0 and x <= 1)) return "How much of a feeling there is lies between 0 and 1.";
        if (!(f.strength >= 0 and f.strength <= 1)) return "The strength of a feeling lies between 0 and 1.";
        if (f.way == .recording and f.file.len == 0) return "There is no recording to take the feeling from.";
        return null;
    }
};

/// `error` codes an engine may use; anything else is taken as `internal`.
pub const Code = enum {
    unsupported_option,
    input_invalid,
    input_too_large,
    out_of_memory,
    model_missing,
    model_invalid,
    device_unavailable,
    no_space,
    refused,
    internal,

    pub fn of(text: []const u8) Code {
        return std.meta.stringToEnum(Code, text) orelse .internal;
    }
    /// For the user, when the engine gave no words of its own.
    pub fn say(c: Code) []const u8 {
        return switch (c) {
            .unsupported_option => "The engine can not use one of the settings.",
            .input_invalid => "The engine could not read an input file.",
            .input_too_large => "An input is too large for this model.",
            .out_of_memory => "There is not enough memory for this size.",
            .model_missing => "Files of the model are missing.",
            .model_invalid => "The model's files are damaged or of another kind.",
            .device_unavailable => "The graphics card can not be used right now.",
            .no_space => "The disk is full.",
            .refused => "The model refused this request.",
            .internal => "The engine failed.",
        };
    }
};

/// One piece of work. Only what the model's manifest allows is sent; a
/// value the engine can not use is an error event, never a silent change.
pub const Run = struct {
    id: u64 = 0,
    task: Task = .image,
    workflow: Workflow = .create,
    /// The model's id in the manifest.
    model: []const u8 = "",
    /// An empty folder of this run; results and previews go there.
    out: []const u8 = "",
    /// What to make, or the text to speak.
    prompt: []const u8 = "",
    negative: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    steps: u32 = 0,
    guidance: ?f64 = null,
    seed: u64 = 0,
    /// Results wanted from this run.
    count: u32 = 1,
    /// Input files, absolute paths: PNG or JPEG pictures, WAV sound.
    source: []const u8 = "",
    /// White is changed, black is kept; as large as the source.
    mask: []const u8 = "",
    end_image: []const u8 = "",
    references: List([]const u8, 16) = .{},
    strength: ?f64 = null,
    /// `upscale`: 2 doubles both sides.
    scale: ?f64 = null,
    /// `extend`: pixels to add on each side.
    left: u32 = 0,
    top: u32 = 0,
    right: u32 = 0,
    bottom: u32 = 0,
    /// Video and music.
    seconds: ?f64 = null,
    fps: ?f64 = null,
    /// Speech: a voice of the manifest, or a recording to copy.
    voice: []const u8 = "",
    voice_file: []const u8 = "",
    voice_text: []const u8 = "",
    language: []const u8 = "",
    speed: ?f64 = null,
    /// Transcripts: wanted beside the words.
    timestamps: bool = false,
    speakers: bool = false,
    /// `transcribe`: names and words that will be said.
    hint: []const u8 = "",
    /// `transcribe`: written in English, whatever language is spoken. Sent to
    /// models that say `translates`; `language` is the one that is spoken.
    translate: bool = false,
    preview: bool = false,
    /// Values for the manifest's own options: {"id":value}.
    options: shape.Raw = .{},
    // Sound engines. `edit_speech`: `voice_text` is what the source says now,
    // `prompt` what it should say, the first of `ranges` where the change is.
    lyrics: []const u8 = "",
    instrumental: bool = false,
    music_way: MusicWay = .song,
    ranges: List(Range, 8) = .{},
    /// For a text whose lines begin with "Speaker 1:", "Speaker 2:" ...
    cast: List(Speaker, 4) = .{},
    /// `speech`: with which feeling. Null: as the voice speaks.
    feeling: ?Feeling = null,
    /// Only read the model into memory; there is nothing to make. Sent to
    /// engines whose manifest says `loads`.
    load_only: bool = false,
};

pub const Request = union(enum) { run: *const Run, cancel: u64, quit };

/// A request as a line with its end.
pub fn writeRequest(out: []u8, r: Request) error{TooLong}![]const u8 {
    if (out.len == 0) return error.TooLong;
    var w = json.Writer.init(out[0 .. out.len - 1]);
    w.beginObject();
    w.field("op", @tagName(r));
    switch (r) {
        .run => |x| shape.write(&w, Run, x),
        .cancel => |id| {
            var buf: [24]u8 = undefined;
            w.key("id");
            w.raw(std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable);
        },
        .quit => {},
    }
    w.endObject();
    if (w.overflow or w.len + 1 > max_line) return error.TooLong;
    out[w.len] = '\n';
    return out[0 .. w.len + 1];
}

const Head = struct { op: []const u8 = "", ev: []const u8 = "", id: ?u64 = null };
pub const Heard = union(enum) { run, cancel: u64, quit };

/// For engines: one line from the app. For `.run` it is in `run`.
pub fn readRequest(line: []const u8, run: *Run, room: *Room) (shape.Error || error{Unknown})!Heard {
    var h: Head = undefined;
    try shape.parse(Head, &h, line, room);
    const op = std.meta.stringToEnum(std.meta.Tag(Heard), h.op) orelse return error.Unknown;
    switch (op) {
        .quit => return .quit,
        .cancel => return .{ .cancel = h.id orelse return error.WrongKind },
        .run => {
            try shape.parse(Run, run, line, room);
            return .run;
        },
    }
}

pub const Kind = enum {
    /// A PNG or JPEG file.
    image,
    /// A WAV file.
    audio,
    /// A folder with 000001.png, 000002.png, ... and, for sound, audio.wav.
    frames,
};

pub const Event = union(enum) {
    /// The model is being read. 0 to 1.
    loading: Loading,
    ready: Ready,
    progress: Progress,
    /// A rough picture of what is being made. Each has a new name.
    preview: Preview,
    result: Result,
    /// A piece of a transcript, in order.
    text: Text,
    /// Something the user should know that stops nothing.
    note: Note,
    done: Done,
    @"error": Failure,

    pub const Loading = struct { fraction: f64 = 0 };
    /// `facts`: what was loaded and how, to show. Comes again when they change.
    pub const Ready = struct { model: []const u8 = "", load_ms: u64 = 0, facts: List(Fact, 10) = .{} };
    pub const Fact = struct { name: []const u8 = "", value: []const u8 = "" };
    pub const Progress = struct {
        id: u64 = 0,
        /// "reading", "making", "decoding": a word for the user.
        phase: []const u8 = "",
        done: u64 = 0,
        /// 0: not known.
        total: u64 = 0,
        /// Which of `count` results, from 1.
        item: u32 = 0,
    };
    pub const Preview = struct { id: u64 = 0, item: u32 = 0, path: []const u8 = "" };
    pub const Result = struct {
        id: u64 = 0,
        item: u32 = 1,
        kind: Kind = .image,
        path: []const u8 = "",
        /// The seed that makes this one again.
        seed: u64 = 0,
        /// "vocals", "drums": for tasks with several different results.
        name: []const u8 = "",
        fps: f64 = 0,
        frames: u32 = 0,
        /// The end of the text was left out.
        cut: bool = false,
    };
    pub const Text = struct { id: u64 = 0, from_ms: u64 = 0, to_ms: u64 = 0, speaker: []const u8 = "", text: []const u8 = "" };
    pub const Note = struct { id: u64 = 0, text: []const u8 = "" };
    pub const Done = struct { id: u64 = 0, cancelled: bool = false, ms: u64 = 0 };
    /// Without an id the engine itself failed and is leaving.
    pub const Failure = struct { id: ?u64 = null, code: []const u8 = "", message: []const u8 = "" };
};

/// One line of an engine. `error.Unknown`: a kind of event of a later
/// version, which may be passed over.
pub fn readEvent(line: []const u8, room: *Room) (shape.Error || error{Unknown})!Event {
    var h: Head = undefined;
    try shape.parse(Head, &h, line, room);
    inline for (@typeInfo(Event).@"union".field_names) |name| if (std.mem.eql(u8, name, h.ev)) {
        var x: @FieldType(Event, name) = undefined;
        try shape.parse(@TypeOf(x), &x, line, room);
        return @unionInit(Event, name, x);
    };
    return error.Unknown;
}
/// For engines.
pub fn writeEvent(out: []u8, e: Event) error{TooLong}![]const u8 {
    if (out.len == 0) return error.TooLong;
    var w = json.Writer.init(out[0 .. out.len - 1]);
    w.beginObject();
    w.field("ev", @tagName(e));
    switch (e) {
        inline else => |*x| shape.write(&w, @TypeOf(x.*), x),
    }
    w.endObject();
    if (w.overflow or w.len + 1 > max_line) return error.TooLong;
    out[w.len] = '\n';
    return out[0 .. w.len + 1];
}

// ── What an engine offers ───────────────────────────────────────────────────

pub const Voice = struct { id: []const u8 = "", name: []const u8 = "", language: []const u8 = "", about: []const u8 = "" };

/// A setting only this model knows. The app draws it and sends its value.
pub const Option = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    help: []const u8 = "",
    kind: enum { number, toggle, choice, text } = .number,
    min: f64 = 0,
    max: f64 = 1,
    step: f64 = 0.05,
    /// For a number; for a toggle 0 or 1; for a choice its position.
    usual: f64 = 0,
    choices: List([]const u8, 20) = .{},
    task: ?Task = null,
    /// The id of another option: this one is only shown while that one is not
    /// at its usual value.
    needs: []const u8 = "",
    /// For pictures and films: only in these ways of working; none named means all.
    workflows: List(Workflow, 8) = .{},
    /// So many times as long takes the work while a toggle is not at its
    /// usual value.
    times: f64 = 1,
    /// The same for each of `choices`, in their order: 1 for the usual one.
    /// None: they all take the same time.
    choice_times: List(f64, 8) = .{},

    pub fn fits(o: *const Option, task: Task, flow: Workflow) bool {
        if (o.task) |only| if (only != task) return false;
        return (task != .image and task != .video) or o.workflows.n == 0 or std.mem.indexOfScalar(Workflow, o.workflows.slice(), flow) != null;
    }
};

pub const Need = enum { never, may, must };

/// What a text in a language needs so that the model reads it well.
pub const Hint = struct { language: []const u8 = "", text: []const u8 = "" };

/// A size the model was made for.
pub const Shape = struct { name: []const u8 = "", width: u32 = 0, height: u32 = 0 };

pub const Model = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    /// The licence's name, shown before the first use.
    license: []const u8 = "",
    note: []const u8 = "",
    /// How to write a prompt for it, and a page that tells more.
    tip: []const u8 = "",
    tip_link: []const u8 = "",
    /// Below the models folder, or absolute; must exist to be offered.
    path: []const u8 = "",
    memory_mb: u32 = 0,
    tasks: List(Task, 8) = .{},
    workflows: List(Workflow, 8) = .{},
    // Pictures and video.
    min_side: u32 = 256,
    max_side: u32 = 1024,
    /// Width and height are multiples of this.
    grid: u32 = 16,
    max_pixels: u64 = 0,
    width: u32 = 1024,
    height: u32 = 1024,
    /// To choose from; none: the app works some out from width and height.
    sizes: List(Shape, 24) = .{},
    max_steps: u32 = 50,
    steps: u32 = 20,
    /// 0: the model takes no guidance and no negative prompt.
    max_guidance: f64 = 0,
    guidance: f64 = 0,
    max_count: u32 = 1,
    max_references: u32 = 0,
    strength: f64 = 0.6,
    preview: bool = false,
    end_image: bool = false,
    start_image: bool = false,
    /// `create` works from a first picture only.
    needs_start: bool = false,
    /// The same model in several forms, each with files of its own: those
    /// with the same `family` are one, and the app asks which `form` is
    /// wanted before it loads or fetches one of them.
    family: []const u8 = "",
    form: []const u8 = "",
    fps: List(f64, 8) = .{},
    min_seconds: f64 = 1,
    max_seconds: f64 = 5,
    seconds: f64 = 5,
    sound: bool = false,
    // Sound.
    voices: List(Voice, 64) = .{},
    languages: List([]const u8, 64) = .{},
    /// Shown where one of these languages is chosen.
    language_hints: List(Hint, 8) = .{},
    max_text: u32 = 4000,
    min_speed: f64 = 1,
    max_speed: f64 = 1,
    /// A recording can be the voice; `voice_text`: its words are needed.
    clone: bool = false,
    voice_text: bool = false,
    /// It speaks with `Run.feeling`.
    feelings: bool = false,
    timestamps: bool = false,
    speakers: bool = false,
    /// Characters of `Run.hint`; 0: it takes none.
    max_hint: u32 = 0,
    /// It knows `Run.translate`.
    translates: bool = false,
    /// Longest sound it reads, 0: any.
    max_input_s: u32 = 0,
    /// `separate`: the names of its results, in their order.
    parts: List([]const u8, 8) = .{},
    /// About how many seconds a minute of the source takes on a graphics
    /// card; the app corrects it by what it measures. 0: not said.
    work_s: f64 = 0,
    /// Ways to make music; none named: `song` only.
    music_ways: List(MusicWay, 8) = .{},
    lyrics: Need = .never,
    /// `must`: it never sings.
    instrumental: Need = .never,
    /// Parts of a source that can be marked, and speakers of one text.
    max_ranges: u32 = 0,
    max_cast: u32 = 0,
    /// `edit_speech`: `Run.voice_text` is needed.
    present_words: bool = false,
    options: List(Option, 40) = .{},

    pub fn can(m: *const Model, task: Task) bool {
        return std.mem.indexOfScalar(Task, m.tasks.slice(), task) != null;
    }
    pub fn does(m: *const Model, flow: Workflow) bool {
        return if (m.workflows.n == 0) flow == .create else std.mem.indexOfScalar(Workflow, m.workflows.slice(), flow) != null;
    }
};

pub const Manifest = struct {
    protocol: u32 = 0,
    id: []const u8 = "",
    name: []const u8 = "",
    /// A file in the manifest's own folder.
    program: []const u8 = "",
    args: List([]const u8, 16) = .{},
    /// It knows `Run.load_only`.
    loads: bool = false,
    models: List(Model, 16) = .{},

    /// Null: usable. Otherwise what is wrong with it.
    pub fn problem(m: *const Manifest) ?[]const u8 {
        if (m.protocol != version) return "The engine speaks another version of the protocol.";
        if (m.id.len == 0 or m.program.len == 0) return "The engine's description has no id or no program.";
        // Only a program beside the description: never a path.
        if (std.mem.indexOfAny(u8, m.program, "/\\:") != null or std.mem.eql(u8, m.program, "..")) return "The engine's program must be beside its description.";
        for (m.models.slice()) |*x| {
            if (x.id.len == 0 or x.name.len == 0 or x.tasks.n == 0) return "A model in the description has no id, name or task.";
            if (x.grid == 0 or x.min_side == 0 or x.min_side > x.max_side or x.max_steps == 0 or x.max_count == 0) return "A model in the description has impossible sizes.";
            for (x.sizes.slice()) |z| if (z.width % x.grid != 0 or z.height % x.grid != 0 or @min(z.width, z.height) < x.min_side or @max(z.width, z.height) > x.max_side or (x.max_pixels != 0 and @as(u64, z.width) * z.height > x.max_pixels)) return "A model in the description names a size it can not make.";
        }
        return null;
    }
};
pub fn readManifest(out: *Manifest, text: []const u8, room: *Room) shape.Error!void {
    return shape.parse(Manifest, out, text, room);
}

const t = std.testing;

test "media_protocol: a run goes there whole" {
    const S = struct {
        var line: [8192]u8 = undefined;
        var room_buf: [8192]u8 = undefined;
    };
    var run: Run = .{ .id = 7, .task = .image, .workflow = .inpaint, .model = "m", .out = "C:\\a b", .prompt = "a \"red\" cup\n", .width = 512, .height = 768, .guidance = 3.5, .seed = std.math.maxInt(u64), .options = .{ .json = "{\"shift\":2}" } };
    try run.references.add("C:\\r.png");
    var room: Room = .{ .buf = &S.room_buf };
    var got: Run = undefined;
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &run }), &got, &room) == .run);
    try t.expectEqualStrings(run.prompt, got.prompt);
    try t.expectEqualStrings("C:\\r.png", got.references.items[0]);
    try t.expectEqualStrings("{\"shift\":2}", got.options.json);
    try t.expect(got.seed == run.seed and got.workflow == .inpaint and got.guidance.? == 3.5 and got.strength == null and got.count == 1);
    try t.expectEqualStrings("{\"op\":\"cancel\",\"id\":7}\n", try writeRequest(&S.line, .{ .cancel = 7 }));
    try t.expectEqual(7, (try readRequest("{\"op\":\"cancel\",\"id\":7}", &got, &room)).cancel);
    try t.expect(try readRequest("{\"op\":\"quit\"}", &got, &room) == .quit);
    try t.expectError(error.Unknown, readRequest("{\"op\":\"dance\"}", &got, &room));
    var tiny: [20]u8 = undefined;
    try t.expectError(error.TooLong, writeRequest(&tiny, .{ .run = &run }));
}

test "media_protocol: sound fields, and lines from before there were any" {
    const S = struct {
        var line: [8192]u8 = undefined;
        var room_buf: [8192]u8 = undefined;
        var got: Run = undefined;
        var m: Manifest = undefined;
    };
    var room: Room = .{ .buf = &S.room_buf };
    var run: Run = .{ .id = 1, .task = .music, .model = "m", .prompt = "slow", .lyrics = "[verse]\nla", .instrumental = true, .music_way = .again };
    try run.ranges.add(.{ .from = 250, .to = 1500 });
    try run.cast.add(.{ .voice = "a" });
    try run.cast.add(.{ .voice_file = "C:\\v.wav", .voice_text = "hello" });
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &run }), &S.got, &room) == .run);
    try t.expectEqualStrings("[verse]\nla", S.got.lyrics);
    try t.expect(S.got.instrumental and S.got.music_way == .again and S.got.ranges.n == 1 and S.got.ranges.items[0].to == 1500);
    try t.expect(S.got.cast.n == 2);
    try t.expectEqualStrings("hello", S.got.cast.items[1].voice_text);
    try t.expect(try readRequest("{\"op\":\"run\",\"id\":2,\"task\":\"speech\",\"model\":\"k\",\"prompt\":\"Hi.\",\"voice\":\"v\"}", &S.got, &room) == .run);
    try t.expect(S.got.lyrics.len == 0 and !S.got.instrumental and S.got.music_way == .song and S.got.ranges.n == 0 and S.got.cast.n == 0);
    // What is not used is not sent: an older engine sees nothing new.
    const old = try writeRequest(&S.line, .{ .run = &.{ .id = 3, .task = .speech } });
    for ([_][]const u8{ "lyrics", "instrumental", "music_way", "ranges", "cast", "hint", "translate" }) |name| try t.expect(std.mem.indexOf(u8, old, name) == null);
    try readManifest(&S.m, "{\"protocol\":1,\"id\":\"a\",\"program\":\"a.exe\",\"models\":[{\"id\":\"m\",\"name\":\"M\",\"tasks\":[\"music\"]}]}", &room);
    const m = &S.m.models.items[0];
    try t.expect(S.m.problem() == null and m.music_ways.n == 0 and m.lyrics == .never and m.instrumental == .never and m.max_ranges == 0 and m.max_cast == 0 and !m.present_words and m.max_hint == 0);
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &.{ .id = 4, .task = .transcribe, .hint = "Ann, \"Bo\"" } }), &S.got, &room) == .run);
    try t.expectEqualStrings("Ann, \"Bo\"", S.got.hint);
    try t.expect(!S.got.translate and !m.translates);
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &.{ .id = 5, .task = .transcribe, .translate = true } }), &S.got, &room) == .run);
    try t.expect(S.got.translate);
}

test "media_protocol: feelings" {
    const S = struct {
        var line: [8192]u8 = undefined;
        var room_buf: [8192]u8 = undefined;
        var got: Run = undefined;
    };
    var room: Room = .{ .buf = &S.room_buf };
    const run: Run = .{ .id = 1, .task = .speech, .feeling = .{ .sad = 0.35, .calm = 1, .strength = 0.5 } };
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &run }), &S.got, &room) == .run);
    try t.expectEqual(Feeling.Mix{ 0, 0, 0.35, 0, 0, 0, 0, 1 }, S.got.feeling.?.mix());
    try t.expect(S.got.feeling.?.strength == 0.5 and S.got.feeling.?.way == .mixer and !S.got.feeling.?.none());
    // All as usual still says that there is one.
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &.{ .id = 2, .feeling = .{} } }), &S.got, &room) == .run);
    try t.expect(S.got.feeling.?.none() and S.got.feeling.?.strength == Feeling.usual_strength);
    try t.expect(try readRequest(try writeRequest(&S.line, .{ .run = &.{ .id = 3, .feeling = .{ .way = .recording, .file = "C:\\f.wav" } } }), &S.got, &room) == .run);
    try t.expect(!S.got.feeling.?.none() and S.got.feeling.?.problem() == null);
    try t.expectEqualStrings("C:\\f.wav", S.got.feeling.?.file);
    const old = try writeRequest(&S.line, .{ .run = &.{ .id = 4, .task = .speech } });
    try t.expect(std.mem.indexOf(u8, old, "feeling") == null);
    try t.expect((Feeling{ .way = .recording }).problem() != null and (Feeling{ .angry = 1.2 }).problem() != null and (Feeling{ .strength = -1 }).problem() != null);
    var f: Feeling = .{};
    f.set(&.{ 0.1, 0.2, 0, 0, 0, 0, 0, 0.8 });
    try t.expect(f.happy == 0.1 and f.angry == 0.2 and f.calm == 0.8);
}

test "media_protocol: events, known and unknown" {
    var line: [512]u8 = undefined;
    var buf: [512]u8 = undefined;
    var room: Room = .{ .buf = &buf };
    const e = try readEvent(try writeEvent(&line, .{ .result = .{ .id = 3, .item = 2, .kind = .frames, .path = "x", .fps = 24, .frames = 48 } }), &room);
    try t.expect(e.result.kind == .frames and e.result.frames == 48 and e.result.item == 2);
    const f = try readEvent("{\"ev\":\"error\",\"id\":null,\"code\":\"out_of_memory\",\"message\":\"\"}", &room);
    try t.expect(f.@"error".id == null and Code.of(f.@"error".code) == .out_of_memory);
    try t.expectEqual(Code.internal, Code.of("something new"));
    try t.expectError(error.Unknown, readEvent("{\"ev\":\"weather\"}", &room));
    try t.expectError(error.BadJson, readEvent("hello", &room));
}

test "media_protocol: manifests are checked" {
    const S = struct {
        var m: Manifest = undefined;
        var buf: [4096]u8 = undefined;
    };
    var room: Room = .{ .buf = &S.buf };
    try readManifest(&S.m, "{\"protocol\":1,\"id\":\"a\",\"name\":\"A\",\"program\":\"a.exe\",\"models\":[{\"id\":\"m\",\"name\":\"M\",\"tasks\":[\"image\"],\"workflows\":[\"create\",\"edit\"],\"options\":[{\"id\":\"shift\",\"name\":\"Shift\",\"max\":10,\"usual\":3},{\"id\":\"piece\",\"kind\":\"choice\",\"choices\":[\"4 s\",\"8 s\"],\"choice_times\":[0.9,1]}],\"language_hints\":[{\"language\":\"he\",\"text\":\"Signs help.\"}]}]}", &room);
    try t.expectEqual(null, S.m.problem());
    const m = &S.m.models.items[0];
    try t.expect(m.can(.image) and !m.can(.video) and m.does(.edit) and !m.does(.inpaint) and m.grid == 16);
    try t.expectEqual(3, m.options.items[0].usual);
    try t.expect(m.options.items[0].choice_times.n == 0 and m.options.items[1].choice_times.n == 2 and m.options.items[1].choice_times.items[0] == 0.9);
    try t.expect(m.language_hints.n == 1);
    try t.expectEqualStrings("he", m.language_hints.items[0].language);
    S.m.program = "..\\a.exe";
    try t.expect(S.m.problem() != null);
    S.m.program = "a.exe";
    S.m.protocol = 2;
    try t.expect(S.m.problem() != null);
}
