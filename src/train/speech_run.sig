//! One run on speech from its folder to its result, as run.sig's on texts and
//! picture_run.sig's on pictures: the same lines, checkpoints and way to go
//! on. An adapter for Chatterbox's network that turns a text into numbers of
//! sound learns how somebody speaks (speech_model.sig).
//!
//! `Coder` turns recordings and texts into numbers: tools/train_speech_coder.sig's,
//! or a small one for the tests. It is closed before the network that learns
//! is opened.
const std = @import("std");
const gen = @import("image_gen");
const safetensors = @import("safetensors");
const Pool = @import("task_pool").Pool;
const Sha256 = @import("sha256").Sha256;
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const memory_now = @import("memory.sig").free;
const card = @import("card.sig");
const card_model = @import("card_model.sig");
const checkpoint = @import("checkpoint.sig");
const files = @import("files.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const run_parts = @import("run_parts.sig");
const speech_model = @import("speech_model.sig");
const speech_prepare = @import("speech_prepare.sig");
const speech_sample = @import("speech_sample.sig");
const Order = @import("picture_rows.sig").Order;
const Events = @import("events.sig").Events;
const Saver = @import("saver.sig").Saver;
const Watch = @import("watch.sig").Watch;
const Error = run_parts.Error;
const Escaped = run_parts.Escaped;
const Number = run_parts.Number;
const clip = run_parts.clip;

/// `dataset.form` of such a run.
pub const form = "speech";
/// What `--hello` says about speech.
pub const abilities =
    \\{"form":"speech","models":["chatterbox","chatterbox-multilingual","voxcpm2"],"adapters":true,"parameters":{"method":["lora"],"limit":true,"max_steps":true,"epochs":true,"learning_rate":true,"optimizer":["adamw_8bit","adamw","adamw_8bit_paged","adamw_paged","lion_8bit","lion_8bit_paged"],"offload_optimizer":true,"schedule":["linear","cosine","constant_with_warmup","constant"],"batch_size":true,"accumulation":true,"warmup_steps":true,"weight_decay":true,"beta1":true,"beta2":true,"max_gradient":true,"seed":true,"memory_budget":true,"save_every":true,"save_aside":true,"keep_checkpoints":true,"evaluate_every":true,"patience":true,"offload":["off","auto","count"],"offload_layers":true,"prefetch":true,"lora_rank":true,"lora_alpha":true,"lora_dropout":true,"lora_plus":true,"lora_modules":["attention","feed_forward"],"log_every":true,"event_files":true,"language":true,"held_out":true,"sample_text":true}}
;

/// Does the run in this folder ask for speech?
pub fn isWanted(folder: []const u8) bool {
    var b: [4096]u8 = undefined;
    var map = files.Map.open(files.join(&b, folder, "config.json") catch return false) catch return false;
    defer map.close();
    return Json.parse(map.bytes).get("dataset").get("form").is(form);
}

/// What the network is called in the files of an adapter. Both networks have
/// the same shape, so nothing else tells an adapter's from the other.
fn familyOf(many: bool) []const u8 {
    return if (many) "chatterbox-multilingual" else "chatterbox";
}
const other_network = "This adapter was taught to the other one of Chatterbox's two networks, English or 23 languages: choose the model it belongs to";

/// As PEFT names it.
const adapter_file = "adapter_model.safetensors";
/// The files that a coder reads.
pub const Files = struct {
    /// s3gen.safetensors: numbers of sound.
    listener: []const u8 = "",
    /// ve.safetensors: whose voice it is.
    impression: []const u8 = "",
    /// The network that learns; of it the coder uses what makes a voice.
    teller: []const u8 = "",
    letters: []const u8 = "",
    /// "": the model for English.
    chinese: []const u8 = "",
};
/// Graphics memory that stays free when layers are kept that could also be
/// done again: other programs may want some.
const card_spare = 768 << 20;
/// More, when samples are spoken on the way: the network that makes sound out
/// of numbers comes beside the one that learns.
const sample_spare = 768 << 20;

pub const Settings = struct {
    files: Files = .{},
    /// It reads 23 languages.
    many: bool = false,
    /// The file of an adapter to go on with.
    adapter: []const u8 = "",
    // The recordings.
    folder: []const u8 = "",
    how: speech_prepare.How = .{ .folder = "" },
    // The training.
    epochs: ?f64 = null,
    /// 0: as many as suit the number of recordings.
    steps: u64 = 0,
    rate: f64 = 1e-4,
    kind: optimizer.Kind = .eight,
    states_away: enum { no, short, yes } = .no,
    schedule: optimizer.Schedule = .constant,
    lines: u64 = 1,
    warmup: u64 = 0,
    decay: f64 = 0.001,
    beta1: f64 = 0.9,
    beta2: f64 = 0.999,
    max_gradient: f64 = 1,
    seed: u64 = 42,
    save_every: u64 = 0,
    aside: bool = false,
    keep: usize = 2,
    evaluate_every: f64 = 0,
    patience: u64 = 0,
    budget: u64 = 0,
    offload: enum { off, auto, count } = .auto,
    offload_layers: u64 = 8,
    prefetch: u64 = 2,
    rank: usize = 16,
    alpha: f64 = 16,
    dropout: f64 = 0,
    plus: f64 = 0,
    where: speech_model.Where = .{},
    log_every: u64 = 1,
    event_files: bool = false,
    /// Spoken before the first step and with every checkpoint; "": nothing.
    sample_text: []const u8 = "",
};

/// Reading the settings that every run on speech has; the one for VoxCPM2 is
/// speech_flow_run.sig. R has `s`, `memory` and what run_parts names.
pub fn Reading(comptime R: type) type {
    return struct {
        const Common = run_parts.Parts(R);

        pub fn keep(r: *R, v: Json, comptime what: []const u8) Error![]const u8 {
            const room = try r.memory.take(u8, v.raw.len + 1);
            const text = v.text(room) catch return Common.refuse(r, what ++ " cannot be read");
            // Without escapes it lies in the file, which may be closed before.
            if (text.ptr != room.ptr) @memcpy(room[0..text.len], text);
            return room[0..text.len];
        }
        /// A file of the model: what the studio says, what an adapter was made
        /// with, or the first name that is there.
        pub fn find(r: *R, given: Json, before: Json, folder: []const u8, names: []const []const u8, comptime what: []const u8) Error![]const u8 {
            if (given.there()) return keep(r, given, "The name of a file of the model");
            if (before.there()) {
                const at = try keep(r, before, "The name of a file of the model");
                if (files.exists(at)) return at;
            }
            for (names) |name| {
                var b: [4096]u8 = undefined;
                const at = try files.join(&b, folder, name);
                if (!files.exists(at)) continue;
                const out = try r.memory.take(u8, at.len);
                @memcpy(out, at);
                return out;
            }
            return Common.refuse(r, what);
        }
        /// "training", "logging" and "lora".
        pub fn training(r: *R, all: Json) Error!void {
            const s = &r.s;
            const t = all.get("training");
            if (t.get("method").there() and !t.get("method").is("lora") and !t.get("method").is("qlora")) return Common.refuse(r, "A speech model learns with an adapter: choose LoRA");
            if (t.get("limit").is("epochs")) s.epochs = t.get("epochs").float() orelse 10;
            if (s.epochs) |e| if (!(e > 0 and e <= 1e6)) return Common.refuse(r, "The number of passes must be above 0");
            s.steps = Common.whole(t, "max_steps", 0);
            const named = if (t.get("optimizer").there()) t.get("optimizer").word() else "adamw_8bit";
            const paged = std.mem.endsWith(u8, named, "_paged");
            const plain = named[0 .. named.len - if (paged) "_paged".len else 0];
            s.kind = if (std.mem.eql(u8, plain, "adamw")) .full else if (std.mem.eql(u8, plain, "adamw_8bit")) .eight else if (std.mem.eql(u8, plain, "lion_8bit")) .lion else return Common.refuse(r, "This optimizer cannot be used for speech yet");
            // Lion's steps are longer: each number moves by the whole rate.
            s.rate = Common.number(t, "learning_rate", if (s.kind == .lion) 2e-5 else 1e-4);
            s.states_away = if (t.get("offload_optimizer").yes(false)) .yes else if (paged) .short else .no;
            if (t.get("schedule").there()) s.schedule = std.meta.stringToEnum(optimizer.Schedule, t.get("schedule").word()) orelse return Common.refuse(r, "This schedule cannot be used yet");
            s.lines = @max(1, Common.whole(t, "batch_size", 1)) * @max(1, Common.whole(t, "accumulation", 1));
            if (s.lines > 4096) return Common.refuse(r, "A step can take 4096 recordings at most");
            s.warmup = Common.whole(t, "warmup_steps", 0);
            s.decay = Common.number(t, "weight_decay", 0.001);
            s.beta1 = Common.number(t, "beta1", 0.9);
            s.beta2 = Common.number(t, "beta2", if (s.kind == .lion) 0.99 else 0.999);
            s.max_gradient = Common.number(t, "max_gradient", 1);
            s.seed = Common.whole(t, "seed", 42);
            if (t.get("devices").there() and !t.get("devices").is("auto") and !t.get("devices").is("one")) return Common.refuse(r, "A run for a voice uses one graphics card. Choose one card, or leave the choice to the engine");
            r.which = run_parts.firstCard(t) orelse return Common.refuse(r, "One of the chosen graphics cards has a name that is not known");
            s.save_every = Common.whole(t, "save_every", 0);
            s.aside = t.get("save_aside").yes(false);
            s.keep = @intCast(Common.whole(t, "keep_checkpoints", 2));
            s.evaluate_every = Common.number(t, "evaluate_every", 0);
            s.patience = Common.whole(t, "patience", 0);
            s.budget = @intFromFloat(std.math.clamp(Common.number(t, "memory_budget", 0), 0, 1024) * (1 << 30));
            if (t.get("offload").there()) s.offload = std.meta.stringToEnum(@TypeOf(s.offload), t.get("offload").word()) orelse return Common.refuse(r, "This way to keep layers in RAM is not known");
            s.offload_layers = Common.whole(t, "offload_layers", 8);
            s.prefetch = @min(8, Common.whole(t, "prefetch", 2));
            s.log_every = @max(1, Common.whole(all.get("logging"), "log_every", 1));
            s.event_files = all.get("logging").get("event_files").yes(false);

            const l = all.get("lora");
            s.rank = @intCast(Common.whole(l, "lora_rank", 16));
            if (s.rank < 1 or s.rank > 256) return Common.refuse(r, "The rank must be 1 to 256");
            s.alpha = Common.number(l, "lora_alpha", @floatFromInt(s.rank));
            if (!(s.alpha > 0)) return Common.refuse(r, "Alpha must be above 0");
            s.dropout = Common.number(l, "lora_dropout", 0);
            if (!(s.dropout >= 0 and s.dropout < 1)) return Common.refuse(r, "Dropout must be at least 0 and below 1");
            s.plus = Common.number(l, "lora_plus", 0);
            if (l.get("lora_kind").there() and !l.get("lora_kind").is("lora")) return Common.refuse(r, "Speech models learn with the plain kind of adapter, LoRA");
            var modules = l.get("lora_modules").items();
            while (modules.next()) |x| {
                if (x.is("feed_forward")) s.where.feed_forward = true else if (!x.is("attention")) return Common.refuse(r, "The layers of a speech model are named attention and feed_forward");
            }
        }
        /// "speech": the recordings, and what is spoken on the way.
        pub fn recordings(r: *R, all: Json) Error!void {
            const s = &r.s;
            var b: [4096]u8 = undefined;
            s.folder = if (all.get("speech").get("folder").there()) try keep(r, all.get("speech").get("folder"), "The folder of the recordings") else r.folder;
            const kept = try Common.path(r, &b, "prepared");
            const room = try r.memory.take(u8, kept.len);
            @memcpy(room, kept);
            s.how = .{ .folder = room, .held = @intCast(Common.whole(all.get("speech"), "held_out", 0)), .seed = s.seed };
            if (all.get("speech").get("language").there()) s.how.language = try keep(r, all.get("speech").get("language"), "The language");
            if (s.how.held > 1000) return Common.refuse(r, "At most 1000 recordings can be held out");
            if (all.get("speech").get("sample_text").there()) s.sample_text = std.mem.trim(u8, try keep(r, all.get("speech").get("sample_text"), "The text that is spoken on the way"), " \r\n\t");
        }
    };
}

pub fn Run(comptime Coder: type) type {
    return struct {
        const Self = @This();
        studio: run_parts.Studio,
        memory: Memory = .{},
        pool: *Pool,
        folder: []const u8,
        where: run_parts.Where = .best,
        s: Settings = .{},
        /// For people, when something went wrong.
        why: []const u8 = "",
        text: [64 << 10]u8 = undefined,
        reason: [600]u8 = undefined,
        said: [900]u8 = undefined,
        config: files.Map = .{},
        rows_file: files.Map = .{},
        coder: Coder = undefined,
        rows: speech_prepare.Rows = .{},
        prepared: speech_prepare.Prepared = .{},
        told: u64 = 0,
        weights: files.Map = .{},
        infos: [1024]safetensors.TensorInfo = undefined,
        m: model.Model(f32) = undefined,
        tables: speech_model.Tables = .{},
        bench: speech_model.Bench = .{},
        voice: []f32 = &.{},
        numbers: []u16 = &.{},
        sample_letters: []const u16 = &.{},
        sample_file: []u8 = &.{},
        desk: speech_sample.Desk = undefined,
        /// The step after which the last sample was spoken.
        sampled: ?u64 = null,
        states: []optimizer.State = &.{},
        best: [][]f32 = &.{},
        pieces: [][]u8 = &.{},
        head: checkpoint.Head = .{ .fingerprint = 0 },
        saver: Saver = .{},
        events: Events = .{},
        card: card.Card = .{},
        which: card.Card.Which = .{ .index = 0 },
        gauge: ?card.Gauge = null,
        gauge_at: u64 = 0,
        on_card: bool = false,
        copying: f64 = 0,
        waiting: f64 = 0,
        engine: card_model.Engine = undefined,
        wish: run_parts.Wish = .go_on,
        wish_at: u64 = 0,
        last_loss: f64 = 0,

        const Common = run_parts.Parts(Self);
        const say = Common.say;
        const phase = Common.phase;
        const log = Common.log;
        const bye = Common.bye;
        const look = Common.look;
        const enough = Common.enough;
        const path = Common.path;
        const refuse = Common.refuse;
        const whole = Common.whole;
        const number = Common.number;
        const stay = Common.stay;
        const blame = Common.blame;
        const gather = Common.gather;
        const save = Common.save;
        const settle = Common.settle;
        const finish = Common.finish;
        const Own = Reading(Self);
        const keep = Own.keep;
        const find = Own.find;
        const training = Own.training;
        const recordings = Own.recordings;
        const keepSample = speech_sample.Parts(Self).keepSample;
        const silent = speech_sample.Parts(Self).silent;
        pub fn paramList(r: *const Self) []model.Param(f32) {
            return r.m.params;
        }
        pub fn layerCount(r: *const Self) usize {
            return r.m.layers.len;
        }

        /// Does the whole run; the last line is the caller's when it fails.
        pub fn go(r: *Self, from: ?u64) Error!void {
            defer {
                r.settle() catch {};
                r.card.close();
                r.weights.close();
                r.config.close();
                r.rows_file.close();
                r.events.close();
            }
            if (memory_now()) |free| r.memory.limit = free -| (1 << 30);
            r.phase("starting", "Reading the settings");
            try r.settings();
            r.phase("loading_data", "Reading the rows");
            if (!try r.data()) return r.bye();
            r.phase("loading_model", "Reading the weights");
            try r.open();
            if (r.look() != .go_on) return r.bye();
            r.phase("preparing", "Making room for the training");
            try r.train(from);
            // Nobody asks for the numbers of the recordings again.
            if (r.wish == .go_on) r.prepared.clear();
        }
        /// Something of the coder, the files or the preparation went wrong.
        fn trouble(r: *Self, e: anyerror) Error {
            return switch (e) {
                error.Stopped => error.Stopped,
                error.NotEnoughMemory => error.NotEnoughMemory,
                error.NotEnoughSpace => error.NotEnoughSpace,
                error.NoRows => blk: {
                    const f = &r.prepared.found;
                    r.why = if (r.s.how.held > 0 and f.bad < r.rows.list.len) "Fewer recordings can be used than are to be held out: hold out fewer" else std.fmt.bufPrint(&r.said, "None of the recordings can be used. Of the first, {s}: {s}", .{ clip(f.first_bad, 500), f.why }) catch "None of the recordings can be used";
                    break :blk error.Refused;
                },
                error.NoNumber => r.refuse("The model made numbers that are none out of a recording: its files are damaged"),
                error.OutOfMemory => r.refuse("The graphics card has too little free memory to listen to the recordings. Close other programs that use it, such as a chat model"),
                error.Card => r.refuse("The graphics card failed while it listened to the recordings. Try again, and close other programs that use it"),
                error.WrongModel => blk: {
                    r.why = std.fmt.bufPrint(&r.said, "{s} is not the file it should be, or it is damaged: {s}", .{ gen.weights.file_name, gen.weights.misfit }) catch "A file of the model is not what it should be";
                    break :blk error.Refused;
                },
                else => blk: {
                    const more = if (e == files.trouble_error) files.trouble else @errorName(e);
                    r.why = std.fmt.bufPrint(&r.said, "The recordings could not be prepared: {s}", .{clip(more, 800)}) catch "The recordings could not be prepared";
                    break :blk error.Refused;
                },
            };
        }

        // ── Getting ready ───────────────────────────────────────────────────

        fn settings(r: *Self) Error!void {
            var b: [4096]u8 = undefined;
            r.config = try files.Map.open(try r.path(&b, "config.json"));
            const all = Json.parse(r.config.bytes);
            if (!all.get("format").is("sbai-training") or all.get("version").int() != 1) return r.refuse("The configuration of this run cannot be read");
            const s = &r.s;
            const given = all.get("model");
            if (!given.get("local").yes(false)) return r.refuse("Download this model first, then choose it from this computer");
            var id = try r.keep(given.get("id"), "The model's folder");
            // What an earlier run wrote beside its adapter.
            var about_file: files.Map = .{};
            defer about_file.close();
            var before: Json = .{};
            if (given.get("adapter").yes(false)) {
                const is_one = std.ascii.endsWithIgnoreCase(id, ".safetensors");
                const at = try files.join(&b, if (is_one) std.fs.path.dirname(id) orelse "." else id, "about.json");
                if (files.exists(at)) {
                    about_file = try files.Map.open(at);
                    before = Json.parse(about_file.bytes);
                }
                s.adapter = if (is_one) id else try r.find(.{}, .{}, id, &.{adapter_file}, "The adapter's folder holds no " ++ adapter_file);
                const base = if (given.get("base").there()) given.get("base") else before.get("base");
                if (!base.there()) return r.refuse("This adapter does not tell which model it belongs to: choose the model as well");
                id = try r.keep(base, "The model's folder");
                if (!files.exists(id)) {
                    r.why = std.fmt.bufPrint(&r.said, "The adapter belongs to the model {s}, which is not on this computer at that place", .{clip(id, 500)}) catch "The adapter's model is not on this computer";
                    return error.Refused;
                }
            }
            const is_file = std.ascii.endsWithIgnoreCase(id, ".safetensors");
            const home = if (is_file) std.fs.path.dirname(id) orelse "." else id;
            const f = &s.files;
            const p = all.get("speech");
            // The file tells; a folder may hold both.
            s.many = if (is_file) std.mem.indexOf(u8, std.fs.path.basename(id), "mtl") != null else p.get("many").yes(before.get("family").is("chatterbox-multilingual"));
            if (before.get("family").there() and !before.get("family").is(familyOf(s.many))) return r.refuse(other_network);
            f.teller = if (is_file) id else if (s.many) try r.find(.{}, .{}, home, &.{ "t3_mtl23ls_v3.safetensors", "t3_mtl23ls_v2.safetensors" }, "The model's folder holds no t3_mtl23ls_v3.safetensors, the network for 23 languages") else try r.find(.{}, .{}, home, &.{"t3_cfg.safetensors"}, "The model's folder holds no t3_cfg.safetensors");
            f.listener = try r.find(.{}, .{}, home, &.{"s3gen.safetensors"}, "The file s3gen.safetensors is missing beside the model");
            f.impression = try r.find(.{}, .{}, home, &.{"ve.safetensors"}, "The file ve.safetensors is missing beside the model");
            f.letters = if (s.many) try r.find(.{}, .{}, home, &.{"grapheme_mtl_merged_expanded_v1.json"}, "The file grapheme_mtl_merged_expanded_v1.json is missing beside the model") else try r.find(.{}, .{}, home, &.{"tokenizer.json"}, "The file tokenizer.json is missing beside the model");
            if (s.many) f.chinese = try r.find(.{}, .{}, home, &.{"Cangjie5_TC.json"}, "The file Cangjie5_TC.json is missing beside the model");

            try r.training(all);
            try r.recordings(all);
        }
        /// Rows, recordings and texts. False: the run was stopped.
        fn data(r: *Self) Error!bool {
            const s = &r.s;
            var b: [4096]u8 = undefined;
            r.rows_file = try files.Map.open(try r.path(&b, "rows.jsonl"));
            r.rows.read(&r.memory, r.rows_file.bytes, s.folder) catch |e| return if (e == error.NoRows) r.refuse("None of the rows names a recording") else error.NotEnoughMemory;
            if (r.rows.skipped > 0) r.log("warning", "{d} rows name no recording and are left out", .{r.rows.skipped});
            const p = &r.prepared;
            r.coder.open(r.pool, &s.files, r.where == .processor) catch |e| return r.trouble(e);
            {
                defer r.coder.close();
                p.make(&r.memory, &r.coder, &r.rows, &s.how, .{ .context = r, .step = preparing }) catch |e| {
                    if (e == error.Stopped) return false;
                    return r.trouble(e);
                };
                if (s.sample_text.len > 0) {
                    const said: []const u16 = r.coder.letters(s.sample_text, s.how.language, try r.memory.take(u16, speech_model.most_letters)) catch |e| return r.unspoken(e);
                    if (said.len > speech_sample.most_text) return r.unspoken(error.LongText);
                    r.sample_letters = said;
                }
            }
            const f = &p.found;
            r.log("info", "{d} recordings to learn from, {d} held out: {d} minutes of {d} speakers; {d} of them had to be listened to", .{ p.learned, p.list.len - p.learned, (f.numbers + 30 * speech_model.per_second) / (60 * speech_model.per_second), r.rows.speakers, f.made });
            if (f.bad > 0) r.log("warning", "{d} rows cannot be used. The first is {s}: {s}", .{ f.bad, clip(f.first_bad, 500), f.why });
            if (f.alone > 0) r.log("info", "{d} speakers have one recording only: it is learned with its own voice, which teaches less", .{f.alone});
            var hash: Sha256 = .init();
            hash.update(r.config.bytes);
            hash.update(r.rows_file.bytes);
            hash.update(std.mem.asBytes(&p.mark()));
            const digest = hash.final();
            r.head.fingerprint = std.mem.readInt(u64, digest[0..8], .little);
            return true;
        }
        fn unspoken(r: *Self, e: anyerror) Error {
            const reason = speech_prepare.why(e) orelse return r.trouble(e);
            r.why = std.fmt.bufPrint(&r.said, "The text to speak on the way cannot be used: {s}", .{if (e == error.LongText) "it is too long" else reason}) catch unreachable;
            return error.Refused;
        }
        fn preparing(raw: *anyopaque, done: usize, total: usize) bool {
            const r: *Self = @ptrCast(@alignCast(raw));
            const now = r.studio.now(r.studio.context);
            if (now -% r.told >= 500 or done == total) {
                r.told = now;
                r.say("{{\"type\":\"phase\",\"phase\":\"preparing\",\"message\":\"Listening to the recordings\",\"done\":{d},\"total\":{d}}}", .{ done, total });
            }
            return r.look() != .go_on;
        }
        /// The network that learns, and its new adapters.
        fn open(r: *Self) Error!void {
            const s = &r.s;
            gen.weights.file_name = std.fs.path.basename(s.files.teller);
            r.weights = try files.Map.open(s.files.teller);
            const file = safetensors.Index.parse(r.weights.bytes, &r.infos) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
            speech_model.fill(&r.m, &r.tables, &r.memory, r.pool, &file) catch |e| return r.trouble(e);
            if (r.tables.width != r.prepared.width) return r.refuse("The model and the files that prepare its recordings do not belong together");
            for (r.prepared.list) |*x| {
                if (x.letters.len > r.tables.places) return r.refuse("A text is longer than the model has places for");
                for (x.letters) |id| if (id >= r.tables.letters) return r.refuse("The model's letters and its network do not belong together");
            }
            if (s.adapter.len == 0) {
                speech_model.adapters(&r.m, &r.memory, s.rank, random.keyOf(s.seed, &.{51}), s.where) catch |e| return r.trouble(e);
            } else {
                gen.weights.file_name = "The adapter";
                var map = try files.Map.open(s.adapter);
                defer map.close();
                // The file says it too, as about.json may not lie beside it.
                if (safetensors.SafetensorsFile.init(map.bytes.ptr, map.bytes.len)) |x| {
                    const own = Json.parse(x.headerJson()).get("__metadata__").get("sbai_model");
                    if (own.there() and !own.is(familyOf(s.many))) return r.refuse(other_network);
                }
                const index = safetensors.Index.parse(map.bytes, try r.memory.take(safetensors.TensorInfo, 1024)) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
                speech_model.finished(&r.m, &r.memory, &index) catch |e| return r.trouble(e);
                s.rank = r.m.rank;
                // Its strength stands beside it.
                s.alpha = @floatFromInt(s.rank);
                var b: [4096]u8 = undefined;
                const beside = try files.join(&b, std.fs.path.dirname(s.adapter) orelse ".", "adapter_config.json");
                if (files.exists(beside)) {
                    var config = try files.Map.open(beside);
                    defer config.close();
                    const told = Json.parse(config.bytes);
                    s.alpha = number(told, "lora_alpha", s.alpha);
                    // (of another program: over the root of the rank)
                    if (told.get("use_rslora").yes(false)) s.alpha *= @sqrt(@as(f64, @floatFromInt(s.rank)));
                }
                if (!(s.alpha > 0)) return r.refuse("The adapter's strength in adapter_config.json is none");
                r.log("info", "It goes on with the adapter as it is: rank {d}, {d} matrices. The settings for new adapters are not used, except dropout and LoRA+", .{ s.rank, r.m.params.len / 2 });
            }
            r.m.scale = @floatCast(s.alpha / @as(f64, @floatFromInt(s.rank)));
        }

        // ── The training ────────────────────────────────────────────────────

        fn train(r: *Self, from: ?u64) Error!void {
            const s = &r.s;
            const m = &r.m;
            const p = &r.prepared;
            const params = m.params;
            r.bench = try .init(&r.memory, p.most, r.tables.width);
            r.voice = try r.memory.take(f32, speech_model.voice_rows * r.tables.width);
            r.numbers = try r.memory.take(u16, speech_model.most_numbers);
            m.stop = .{ .context = r, .ask = enough };
            const speaks = r.sample_letters.len;
            const longest = @max(p.most, if (speaks > 0) speech_sample.tokensFor(speaks) else 0);
            if (speaks > 0) r.desk = try .init(&r.memory, &r.tables, speaks);
            const why = r.toCard(longest) catch |e| return if (e == error.Stopped) r.bye() else if (e == error.Refused) error.Refused else r.blame(@errorCast(e));
            if (!r.on_card) {
                try m.prepare(&r.memory, longest, .on, true, s.dropout > 0);
                if (speaks > 0) try m.remember(&r.memory, 2 * speech_sample.placesFor(speaks));
                if (m.shape.width >= 1024) r.log("warning", "The processor does the work ({s}): a step takes half a minute or more", .{why});
            }
            r.states = try r.memory.take(optimizer.State, params.len);
            var count: usize = 0;
            for (r.states, params, 0..) |*x, *q, i| {
                if (r.on_card and r.engine.plan.states_away) {
                    const at = r.engine.stateRoom(i);
                    @memset(at, 0);
                    x.* = .over(s.kind, at, q.w.len);
                } else x.* = try .init(s.kind, &r.memory, q.w.len);
                count += q.w.len;
            }
            // (all of one size: a line has one recording)
            var order = try Order.init(&r.memory, s.seed, @intCast(s.lines), try r.memory.take(u8, p.learned));
            const total = if (s.epochs) |e| @max(1, @as(u64, @intFromFloat(@ceil(e * @as(f64, @floatFromInt(order.steps.len)) - 1e-6)))) else if (s.steps > 0) s.steps else speech_prepare.usualSteps(p.learned, s.lines);
            const has_held = p.list.len > p.learned and s.evaluate_every > 0;
            const evaluate: u64 = if (has_held) @max(1, @as(u64, @intFromFloat(@round(s.evaluate_every * @as(f64, @floatFromInt(total)))))) else 0;
            if (s.patience > 0 and has_held) {
                r.best = try r.memory.take([]f32, params.len);
                for (r.best, params) |*x, *q| {
                    x.* = try r.memory.take(f32, q.w.len);
                    @memcpy(x.*, q.w);
                }
            }
            try r.gather();
            if (from) |step| {
                var b: [4096]u8 = undefined;
                var name: [40]u8 = undefined;
                r.head = try checkpoint.load(try r.path(&b, std.fmt.bufPrint(&name, "checkpoints/{d}", .{step}) catch unreachable), r.head.fingerprint, r.pieces);
                if (r.head.step != step) return error.Damaged;
            }
            if (r.on_card) {
                r.engine.push(r.states) catch |e| return r.blame(e);
                r.engine.renew() catch |e| return r.blame(e);
                r.log("info", "{d} numbers learn, on the {s}, with {d} MB of its memory and {d} MB of RAM", .{ count, r.card.name, r.engine.d.used >> 20, r.memory.used >> 20 });
            } else {
                m.renew();
                r.log("info", "{d} numbers learn, on the processor ({s}), with {d} MB of memory", .{ count, why, r.memory.used >> 20 });
            }
            r.log("info", "{d} steps make a round through all recordings", .{order.steps.len});
            r.say("{{\"type\":\"begin\",\"step\":{d},\"total\":{d}}}", .{ r.head.step, total });
            if (s.event_files) {
                var b: [4096]u8 = undefined;
                const at = try r.path(&b, "events");
                if (!files.exists(at) and !files.makeFolder(at)) return error.FolderProblem;
                try r.events.open(at, r.head.step);
            }
            // How it speaks before it has learned anything.
            if (r.head.step == 0) try r.sample();
            r.phase("training", "");

            var watch: Watch = .{};
            var saved: ?u64 = from;
            while (r.head.step < total) {
                const began = r.studio.now(r.studio.context);
                const step = r.head.step + 1;
                if (r.on_card) r.engine.forget() catch |e| return r.blame(e) else for (params) |*q| @memset(q.g, 0);
                const which = order.at(step - 1);
                var words: u64 = 0;
                for (which) |i| words += p.list[i].numbers + 1;
                const one = 1 / @as(f64, @floatFromInt(words));
                var sum: f64 = 0;
                var seen: u64 = 0;
                for (which, 0..) |i, k| {
                    if (r.look() == .stop) return r.bye();
                    const line = try r.lineOf(i, random.keyOf(s.seed, &.{ 52, step, k }));
                    const how: model.Learn = .{ .scale = 1, .dropout = s.dropout, .key = random.keyOf(s.seed, &.{ 53, step, k }) };
                    sum += (if (r.on_card) r.engine.train(&line, &how) else m.train(&line, &how)) catch |e| {
                        if (e != error.Stopped) return r.blame(e);
                        // What is saved is the last whole step.
                        return if (r.wish == .stop) r.bye() else r.finish(saved);
                    };
                    seen += line.tokens.len;
                }
                const loss = sum * one;
                var square: f64 = 0;
                if (r.on_card) square = r.engine.square() catch |e| return r.blame(e) else for (params) |*q| {
                    square += optimizer.square(r.pool, q.g);
                }
                const length = @sqrt(square) * one;
                const rate = s.rate * optimizer.rate(s.schedule, step, total, s.warmup);
                switch (watch.look(loss, length)) {
                    .fine => {
                        const cut = if (s.max_gradient > 0 and length > s.max_gradient) s.max_gradient / length else 1;
                        for (params, r.states, 0..) |*q, *x, i| {
                            const how: optimizer.How = .{ .step = step, .rate = if (q.group == .second_factor and s.plus > 0) rate * s.plus else rate, .decay = s.decay, .beta1 = s.beta1, .beta2 = s.beta2, .scale = one * cut, .seed = s.seed };
                            if (r.on_card) r.engine.update(i, &how) catch |e| return r.blame(e) else x.update(r.pool, q.w, q.g, &how, i);
                        }
                        if (r.on_card) r.engine.renew() catch |e| return r.blame(e) else m.renew();
                    },
                    .skip => r.log("warning", "Step {d} gave numbers that are none: the weights stay as they were", .{step}),
                    .stop => return if (std.math.isFinite(loss) and std.math.isFinite(length)) error.CameApart else error.NoNumber,
                }
                r.head.step = step;
                r.head.tokens += seen;
                r.last_loss = loss;
                if (step % s.log_every == 0 or step == total) {
                    r.say("{{\"type\":\"step\",\"step\":{d},\"epoch\":{d:.4},\"loss\":{f},\"learning_rate\":{f},\"gradient\":{f},\"tokens\":{d},\"ms\":{d}}}", .{
                        step,                 @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(order.steps.len)), Number{ .x = loss },
                        Number{ .x = rate },  Number{ .x = length },                                                    r.head.tokens,
                        r.studio.now(r.studio.context) -| began,
                    });
                    try r.events.add("loss", step, loss);
                    try r.events.add("learning_rate", step, rate);
                    try r.events.add("gradient", step, length);
                }
                if (r.saver.ready()) try r.settle();
                if (r.look() != .go_on) break;
                if (evaluate > 0 and (step % evaluate == 0 or step == total)) {
                    r.phase("evaluating", "");
                    const now = r.evaluation() catch |e| {
                        if (e != error.Stopped) return e;
                        if (r.wish == .stop) return r.bye();
                        break;
                    };
                    r.say("{{\"type\":\"evaluation\",\"step\":{d},\"loss\":{f}}}", .{ step, Number{ .x = now } });
                    try r.events.add("evaluation_loss", step, now);
                    if (now < r.head.best) {
                        r.head.best = now;
                        r.head.since_best = 0;
                        if (r.on_card and r.best.len > 0) r.engine.pullWeights() catch |e| return r.blame(e);
                        if (r.best.len > 0) for (r.best, params) |x, *q| @memcpy(x, q.w);
                    } else r.head.since_best += 1;
                    if (s.patience > 0 and r.head.since_best >= s.patience) {
                        r.log("info", "No better for {d} evaluations: the run ends early", .{r.head.since_best});
                        break;
                    }
                    r.phase("training", "");
                }
                if (s.save_every > 0 and step % s.save_every == 0) {
                    try r.save(s.aside);
                    saved = step;
                    try r.sample();
                    r.phase("training", "");
                }
            }
            if (r.wish == .stop) return r.bye();
            // The last checkpoint is written by `finish`.
            if (r.wish == .go_on) try r.sample();
            return r.finish(saved);
        }
        /// Speaks the person's text with the voice of the first recording.
        fn sample(r: *Self) Error!void {
            if (r.sample_letters.len == 0 or r.sampled == r.head.step) return;
            r.sampled = r.head.step;
            const p = &r.prepared;
            const began = r.studio.now(r.studio.context);
            r.phase("evaluating", "Speaking a sample");
            try p.rowsOf(0, r.voice);
            // The second file for 23 languages stutters more, as its makers found.
            const ask: speech_sample.Ask = .{ .voice = r.voice, .letters = r.sample_letters, .seed = r.s.seed, .again = if (std.mem.indexOf(u8, std.fs.path.basename(r.s.files.teller), "v2") != null) 2 else 1.2 };
            const got = (if (r.on_card) r.desk.speak(&r.engine, &r.tables, &ask, r.numbers) else r.desk.speak(&r.m, &r.tables, &ask, r.numbers)) catch |e| {
                // (the steps look at the wish themselves)
                if (e == error.Stopped) return;
                return r.blame(e);
            };
            if (got.len == 0) return r.log("info", "After step {d} nothing is said for the text yet", .{r.head.step});
            r.coder.open(r.pool, &r.s.files, r.where == .processor) catch |e| return r.silent(e);
            defer r.coder.close();
            const sound: []const f32 = r.coder.speak(got, r.rows.list[p.list[0].row].path, r.s.seed) catch |e| return r.silent(e);
            try r.keepSample(sound, Coder.rate, began);
        }
        /// Recording `i`, with the voice that the key takes.
        fn lineOf(r: *Self, i: usize, key: u64) Error!model.Line {
            const p = &r.prepared;
            const numbers = try p.numbersOf(i, r.numbers);
            try p.rowsOf(p.voiceFor(i, key), r.voice);
            return r.bench.line(&r.tables, &.{ .voice = r.voice, .letters = p.list[i].letters, .numbers = numbers });
        }
        /// The loss of the recordings held out, for a number of sound; each
        /// always with the same voice.
        fn evaluation(r: *Self) Error!f64 {
            const p = &r.prepared;
            var sum: f64 = 0;
            var words: u64 = 0;
            for (p.learned..p.list.len) |i| {
                const line = try r.lineOf(i, random.keyOf(r.s.seed, &.{ 54, i }));
                sum += (if (r.on_card) r.engine.loss(&line) else r.m.loss(&line)) catch |e| return r.blame(e);
                words += p.list[i].numbers + 1;
            }
            return sum / @as(f64, @floatFromInt(words));
        }
        /// The run goes to the card when there is one that holds it. Otherwise
        /// the text says why not.
        fn toCard(r: *Self, most: usize) (card_model.Error || error{Refused})![]const u8 {
            const s = &r.s;
            const m = &r.m;
            if (r.where == .processor) return "as it was told to";
            if (card_model.refusal(&m.shape, most, false)) |why| return r.stay("{s}", .{why});
            r.card.openAt(r.which) catch |e| return r.stay("{s}", .{switch (e) {
                error.NoDriver, error.NoCard => "there is no NVIDIA card with its driver",
                error.TooOld => "the NVIDIA card is older than the RTX 30 series",
                else => r.card.trouble(),
            }});
            var room = (r.card.free() catch 0) -| run_parts.card_reserve;
            if (s.budget > 0) room = @min(room, s.budget);
            const e = &r.engine;
            try e.init(&r.memory, m, .{ .most = most, .ahead = if (s.prefetch == 0) 4 else @intCast(s.prefetch), .dropout = s.dropout > 0, .states = s.kind, .answers = if (r.sample_letters.len == 0) .{} else blk: {
                const each = speech_sample.placesFor(r.sample_letters.len);
                break :blk .{ .rows = 2, .longest = each, .least = 2 * each, .most = 2 * each };
            } });
            if (s.states_away == .yes or (s.states_away == .short and e.d.used > room)) {
                try e.putStatesAway();
                r.log("info", "The optimizer's memories wait in RAM ({d} MB)", .{e.state_bytes >> 20});
            }
            const whole_run = e.d.used;
            if (s.offload == .count) try e.putAway(@intCast(@min(s.offload_layers, m.shape.layers)));
            if (e.d.used > room and (s.offload != .auto or !try e.fit(room))) {
                const need = e.d.used;
                r.card.close();
                return r.stay("the run needs {d} MB of graphics memory and {d} MB can be had; {s}shorter recordings or a lower rank need less", .{ need >> 20, room >> 20, if (s.offload == .auto) "" else "more layers in RAM, " });
            }
            // What is free keeps the work of layers, which is faster.
            try e.keepMore(room -| card_spare -| @as(u64, if (r.sample_letters.len > 0) sample_spare else 0));
            if (s.prefetch == 0) e.ahead = 1;
            const bytes = e.ramBytes();
            var ram: []u8 = &.{};
            if (bytes > 0) {
                // Memory that copies fast cannot be moved out, so not all is taken.
                if (r.memory.used + bytes > r.memory.limit) return error.NotEnoughMemory;
                if (r.card.pin(bytes)) |x| {
                    ram = x;
                    r.memory.limit -= bytes;
                } else ram = try r.memory.take(u8, bytes);
                if (e.plan.away > 0) r.log("info", "{d} of {d} layers wait in RAM ({d} MB): all of them would need {d} MB of graphics memory, and {d} MB can be had", .{ e.plan.away, m.shape.layers, (e.plan.away * e.layer_bytes) >> 20, whole_run >> 20, room >> 20 });
            }
            const device = r.card.load(e.d.used) catch {
                const why = r.stay("{s}", .{r.card.trouble()});
                r.card.close();
                return why;
            };
            try e.fill(device, ram);
            r.on_card = true;
            r.gauge = card.Gauge.open(&r.card);
            return "";
        }

        // ── To the disk ─────────────────────────────────────────────────────

        /// The adapter as PEFT writes one, and what it was made with. The run
        /// ends with this.
        pub fn result(r: *Self) Error!void {
            const s = &r.s;
            const params = r.m.params;
            const list = try r.memory.take(files.Tensor, params.len);
            var need: u64 = 1 << 20;
            for (list, params) |*t, *q| {
                t.* = .{ .name = q.name, .shape = .{ q.rows, q.cols }, .numbers = q.w };
                need += t.size();
            }
            var b: [4096]u8 = undefined;
            var f: files.Folder = .{};
            try f.begin(try r.path(&b, "result"), need);
            errdefer f.drop();
            try files.writeTensorsOf(&f, adapter_file, list, familyOf(s.many), try r.memory.take(u8, 4096 + params.len * 200));
            const base = Escaped{ .text = s.files.teller };
            // An earlier adapter may have others than the settings say.
            const forward = for (r.m.layers) |*l| {
                if (l.linear[@backingInt(model.Module.down_proj)].a != model.no_param) break true;
            } else false;
            const names = if (forward) "\"q_proj\",\"k_proj\",\"v_proj\",\"o_proj\",\"gate_proj\",\"up_proj\",\"down_proj\"" else "\"q_proj\",\"k_proj\",\"v_proj\",\"o_proj\"";
            try f.file("adapter_config.json", std.fmt.bufPrint(&r.text, "{{\"peft_type\":\"LORA\",\"task_type\":null,\"base_model_name_or_path\":\"{f}\",\"r\":{d},\"lora_alpha\":{d},\"lora_dropout\":{d},\"use_rslora\":false,\"use_dora\":false,\"bias\":\"none\",\"fan_in_fan_out\":false,\"inference_mode\":true,\"target_modules\":[{s}],\"modules_to_save\":null}}", .{ base, s.rank, s.alpha, s.dropout, names }) catch return error.PathTooLong);
            try f.file("about.json", std.fmt.bufPrint(&r.text, "{{\"kind\":\"speech-lora\",\"family\":\"{s}\",\"base\":\"{f}\",\"language\":\"{f}\",\"recordings\":{d},\"rank\":{d},\"alpha\":{d},\"steps\":{d}}}", .{ familyOf(s.many), base, Escaped{ .text = s.how.language }, r.prepared.learned, s.rank, s.alpha, r.head.step }) catch return error.PathTooLong);
            try f.finish();
        }
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

/// Hears in a file of any kind: numbers out of its bytes.
const Tiny = struct {
    width: usize = speech_model.Little.width,
    mark: u64 = 1,
    pub const rate = 24_000;
    var sound: [64]f32 = undefined;

    fn open(c: *Tiny, _: *Pool, _: *const Files, _: bool) error{Stopped}!void {
        c.* = .{};
    }
    fn close(_: *Tiny) void {}
    pub fn speak(_: *Tiny, numbers: []const u16, _: []const u8, _: u64) error{OutOfMemory}![]const f32 {
        const n: usize = @min(sound.len, numbers.len);
        for (sound[0..n], numbers[0..n]) |*o, x| o.* = @as(f32, @floatFromInt(x)) / 6561;
        return sound[0..n];
    }
    pub fn letters(_: *Tiny, text: []const u8, _: []const u8, out: []u16) speech_prepare.Bad![]const u16 {
        if (text.len > 50) return error.LongText;
        for (out[0..text.len], text) |*o, c| o.* = c % 40;
        return out[0..text.len];
    }
    pub fn hear(_: *Tiny, path: []const u8, numbers: []u16, voice: []f32) (speech_prepare.Bad || files.Error)![]const u16 {
        var map = try files.Map.open(path);
        defer map.close();
        for (numbers[0..map.bytes.len], map.bytes) |*o, c| o.* = @as(u16, c) * 20;
        for (voice, 0..) |*o, i| o.* = @floatCast(random.unit(map.bytes[0], i) - 0.5);
        return numbers[0..map.bytes.len];
    }
};

test "a run on speech: recordings, checkpoints, going on, the result's names" {
    const t = std.testing;
    const S = struct {
        const set = "train-speech-run-test";
        const Little = speech_model.Little;
        var place: []const u8 = set;
        var pool: Pool = .{};
        var run: Run(Tiny) = undefined;
        var said: [512 << 10]u8 = undefined;
        var n: usize = 0;
        var clock: u64 = 0;
        var stop_after: usize = std.math.maxInt(usize);
        var kept: [1 << 20]u8 = undefined;
        var network: [Little.bytes]u8 align(8) = undefined;

        fn say(_: *anyopaque, line: []const u8) void {
            if (n + line.len + 1 > said.len) return;
            @memcpy(said[n..][0..line.len], line);
            said[n + line.len] = '\n';
            n += line.len + 1;
        }
        fn ask(_: *anyopaque) run_parts.Wish {
            return if (std.mem.count(u8, said[0..n], "\"type\":\"step\"") >= stop_after) .stop_and_save else .go_on;
        }
        fn now(_: *anyopaque) u64 {
            clock += 1;
            return clock;
        }
        fn judged(_: *anyopaque, _: u64) ?f64 {
            return null;
        }
        fn rest(_: *anyopaque) void {}
        fn go(from: ?u64) !void {
            n = 0;
            run = .{ .studio = .{ .context = &pool, .say = say, .ask = ask, .now = now, .judged = judged, .rest = rest }, .pool = &pool, .folder = place, .where = .processor };
            defer run.memory.close();
            run.go(from) catch |e| {
                std.debug.print("{t}: {s}; {s}; {s}\n", .{ e, run.why, gen.weights.misfit, files.trouble });
                return e;
            };
        }
        fn count(what: []const u8) usize {
            return std.mem.count(u8, said[0..n], what);
        }
        fn clean() void {
            var b: [200]u8 = undefined;
            for (0..10) |i| files.removeFolder(std.fmt.bufPrint(&b, set ++ "/checkpoints/{d}", .{i}) catch unreachable) catch {};
            for (0..10) |i| files.removeFolder(std.fmt.bufPrint(&b, set ++ "/samples/{d}", .{i}) catch unreachable) catch {};
            for ([_][]const u8{ "/samples", "/checkpoints", "/more/checkpoints/1", "/more/checkpoints", "/more/result", "/more/prepared", "/more", "/other", "/result", "/prepared", "/model", "" }) |x| files.removeFolder(std.fmt.bufPrint(&b, set ++ "{s}", .{x}) catch unreachable) catch {};
        }
    };
    try S.pool.start(3);
    defer S.pool.stop();
    S.clean();
    defer S.clean();
    {
        var f: files.Folder = .{};
        try f.begin(S.set, 0);
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-speech-run-test/model","local":true},
            \\"dataset":{"form":"speech"},
            \\"training":{"max_steps":6,"learning_rate":0.01,"batch_size":2,"warmup_steps":2,"schedule":"linear","optimizer":"adamw","save_every":3,"keep_checkpoints":0,"evaluate_every":0.5,"seed":5},
            \\"lora":{"lora_rank":4,"lora_alpha":2,"lora_dropout":0.1,"lora_modules":["attention","feed_forward"]},
            \\"speech":{"held_out":1,"sample_text":" two "}}
        );
        try f.file("a.wav", "one two three");
        try f.file("b.wav", "four five");
        try f.file("c.wav", "six seven eight nine");
        try f.file("d.wav", "ten");
        try f.file("rows.jsonl",
            \\{"audio":"a.wav","text":"one two three"}
            \\{"audio":"b.wav","text":"four five"}
            \\{"audio":"c.wav","text":"six seven eight nine"}
            \\{"audio":"d.wav","text":"ten"}
            \\{"audio":"none.wav","text":"x"}
        );
        try f.finish();
        var m: files.Folder = .{};
        try m.begin(S.set ++ "/model", 0);
        try m.file("t3_cfg.safetensors", S.Little.write(&S.network));
        for ([_][]const u8{ "s3gen.safetensors", "ve.safetensors", "tokenizer.json", "t3_mtl23ls_v3.safetensors" }) |name| try m.file(name, "-");
        try m.finish();
    }
    try t.expect(isWanted(S.set) and !isWanted(S.set ++ "/model"));

    try S.go(null);
    try t.expect(S.count("\"type\":\"step\"") == 6 and S.count("\"type\":\"evaluation\"") == 2 and S.count("\"type\":\"checkpoint\"") == 2);
    // Before the first step and with both checkpoints.
    try t.expect(S.count("\"type\":\"samples\"") + S.count("nothing is said for the text yet") == 3);
    if (S.count("{\"type\":\"samples\",\"step\":6,\"path\":\"samples/6\",\"count\":1,") == 1) try t.expect(files.exists(S.set ++ "/samples/6/1.wav"));
    try t.expect(S.count("3 recordings to learn from, 1 held out") == 1 and S.count("1 rows cannot be used") == 1);
    try t.expect(std.mem.endsWith(u8, S.said[0..S.n], "{\"type\":\"done\",\"stopped\":false,\"result\":\"result\"}\n"));
    try t.expect(!files.exists(S.set ++ "/prepared") and files.exists(S.set ++ "/result/adapter_config.json") and files.exists(S.set ++ "/result/about.json"));
    const at = S.set ++ "/result/" ++ adapter_file;
    var len: usize = 0;
    {
        var map = try files.Map.open(at);
        defer map.close();
        len = map.bytes.len;
        @memcpy(S.kept[0..len], map.bytes);
        var storage: [64]safetensors.TensorInfo = undefined;
        const index = try safetensors.Index.parse(map.bytes, &storage);
        try t.expectEqual(2 * 7 * 2, index.tensors.len);
        try t.expect(std.mem.indexOf(u8, index.file.headerJson(), "\"sbai_model\":\"chatterbox\"") != null);
        const up = index.find("base_model.model.tfmr.layers.1.self_attn.o_proj.lora_B.weight").?;
        try t.expect(up.shape[0] == S.Little.width and up.shape[1] == 4);
        var sum: f64 = 0;
        for (0..up.size) |i| sum += @abs(try index.view(up.name).?.floatAt(i));
        try t.expect(sum > 0 and std.math.isFinite(sum));
    }

    // From the third step on: the same bits.
    try S.go(3);
    try t.expect(S.count("\"type\":\"step\"") == 3);
    {
        var map = try files.Map.open(at);
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
    // Stopped after the first step: it is saved, and the numbers stay.
    S.stop_after = 1;
    try S.go(null);
    try t.expect(S.count("\"stopped\":true,\"result\":\"result\"") == 1 and files.exists(S.set ++ "/checkpoints/1") and files.exists(S.set ++ "/prepared"));
    S.stop_after = std.math.maxInt(usize);

    // Going on with that adapter: a step that moves nothing gives the same
    // file, whatever the settings say of new adapters.
    {
        var map = try files.Map.open(at);
        defer map.close();
        len = map.bytes.len;
        @memcpy(S.kept[0..len], map.bytes);
        var f: files.Folder = .{};
        try f.begin(S.set ++ "/more", 0);
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-speech-run-test/result","adapter":true,"local":true},
            \\"dataset":{"form":"speech"},"training":{"max_steps":1,"learning_rate":0,"optimizer":"adamw"},"lora":{"lora_rank":8},
            \\"speech":{"folder":"train-speech-run-test"}}
        );
        try f.file("rows.jsonl", "{\"audio\":\"b.wav\",\"text\":\"four\"}\n");
        try f.finish();
    }
    S.place = S.set ++ "/more";
    defer S.place = S.set;
    try S.go(null);
    try t.expect(S.count("rank 4, 14 matrices") == 1 and S.run.s.alpha == 2);
    {
        var map = try files.Map.open(S.set ++ "/more/result/" ++ adapter_file);
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
    // For the other network it is refused, before a recording is heard.
    S.place = S.set ++ "/other";
    {
        var f: files.Folder = .{};
        try f.begin(S.place, 0);
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-speech-run-test/result","base":"train-speech-run-test/model/t3_mtl23ls_v3.safetensors","adapter":true,"local":true},
            \\"dataset":{"form":"speech"},"training":{"max_steps":1},"speech":{"folder":"train-speech-run-test"}}
        );
        try f.file("rows.jsonl", "{\"audio\":\"b.wav\",\"text\":\"four\"}\n");
        try f.finish();
    }
    try t.expectError(error.Refused, S.go(null));
    try t.expectEqualStrings(other_network, S.run.why);
}
