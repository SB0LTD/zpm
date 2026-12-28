//! One run on clips from its folder to its result, as picture_run.sig's on
//! pictures: the same lines, checkpoints and way to go on. An adapter for Wan
//! 2.2 TI2V 5B or Wan 2.1 T2V 1.3B learns what the clips show and how it
//! moves. No samples are drawn on the way: a clip takes minutes.
//!
//! `Coder` turns clips and captions into numbers: film_coder.sig's, or a
//! small one for the tests.
const std = @import("std");
const gen = @import("image_gen");
const video = @import("video_gen");
const safetensors = @import("safetensors");
const Pool = @import("task_pool").Pool;
const Sha256 = @import("sha256").Sha256;
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const memory_now = @import("memory.sig").free;
const card = @import("card.sig");
const card_parts = @import("card_parts.sig");
const checkpoint = @import("checkpoint.sig");
const film_card = @import("film_card.sig");
const film_coder = @import("film_coder.sig");
const film_load = @import("film_load.sig");
const film_model = @import("film_model.sig");
const film_prepare = @import("film_prepare.sig");
const files = @import("files.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const picture_flow = @import("picture_flow.sig");
const picture_prepare = @import("picture_prepare.sig");
const picture_rows = @import("picture_rows.sig");
const random = @import("random.sig");
const run_parts = @import("run_parts.sig");
const Events = @import("events.sig").Events;
const Saver = @import("saver.sig").Saver;
const Watch = @import("watch.sig").Watch;
const Error = run_parts.Error;
const Escaped = run_parts.Escaped;
const Number = run_parts.Number;
const clip = run_parts.clip;

/// `dataset.form` of such a run.
pub const form = "films";
/// What `--hello` says about films.
pub const abilities =
    \\{"form":"films","models":["wan2.2-ti2v-5b","wan2.1-t2v-1.3b"],"adapters":true,"parameters":{"method":["lora"],"limit":true,"max_steps":true,"epochs":true,"learning_rate":true,"optimizer":["adamw_8bit","adamw","adamw_8bit_paged","adamw_paged","lion_8bit","lion_8bit_paged"],"offload_optimizer":true,"schedule":["linear","cosine","constant_with_warmup","constant"],"batch_size":true,"accumulation":true,"warmup_steps":true,"weight_decay":true,"beta1":true,"beta2":true,"max_gradient":true,"seed":true,"memory_budget":true,"save_every":true,"save_aside":true,"keep_checkpoints":true,"evaluate_every":true,"patience":true,"offload":["off","auto","count"],"offload_layers":true,"prefetch":true,"lora_rank":true,"lora_alpha":true,"lora_dropout":true,"lora_plus":true,"lora_modules":["attention","feed_forward"],"log_every":true,"event_files":true,"trigger":true,"side":true,"shapes":true,"frames":true,"pieces":true,"mirror":true,"caption_dropout":true,"levels":["even","middle"],"shift":true,"precision":["auto","file","4","6","8","16"]}}
;

/// Does the run in this folder ask for films?
pub fn isWanted(folder: []const u8) bool {
    var b: [4096]u8 = undefined;
    var map = files.Map.open(files.join(&b, folder, "config.json") catch return false) catch return false;
    defer map.close();
    return Json.parse(map.bytes).get("dataset").get("form").is(form);
}

/// As the picture runs name theirs.
const adapter_file = "pytorch_lora_weights.safetensors";
/// Clips held out that an evaluation looks at, each at some levels.
const most_held = 8;
const held_levels = 4;
const least_side = 128;
/// Clips of this side still fit the rooms of the autoencoder.
const most_side = 928;

const Settings = struct {
    transformer: []const u8 = "",
    names: film_coder.Coder.Names = .{ .vae = "", .vae_config = "", .text = "", .pieces = "" },
    /// The file of an adapter to go on with.
    adapter: []const u8 = "",
    // Clips.
    folder: []const u8 = "",
    trigger: []const u8 = "",
    how: film_prepare.How = undefined,
    levels: picture_flow.Levels = .{ .shift = 5 },
    /// Null: as the file has it.
    bits: ?film_card.Bits = null,
    // The training.
    epochs: ?f64 = null,
    /// 0: as many as suit the number of pictures.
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
    /// Also what works on each token alone, not only attention.
    forward: bool = false,
    log_every: u64 = 1,
    event_files: bool = false,
};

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
        held_file: files.Map = .{},
        coder: Coder = undefined,
        prepared: film_prepare.Prepared = .{},
        /// So many of the clips are learned from; the others are held out.
        learned: usize = 0,
        told: u64 = 0,
        map: files.Map = .{},
        weights: video.files.Gguf = .{},
        kind: ?film_load.Kind = null,
        m: film_model.Model(f32) = undefined,
        flow: picture_flow.Flow(f32) = undefined,
        latents: []f32 = &.{},
        tokens: []f32 = &.{},
        words: []f32 = &.{},
        states: []optimizer.State = &.{},
        best: [][]f32 = &.{},
        pieces: [][]u8 = &.{},
        head: checkpoint.Head = .{ .fingerprint = 0 },
        saver: Saver = .{},
        events: Events = .{},
        card: card.Card = .{},
        gauge: ?card.Gauge = null,
        gauge_at: u64 = 0,
        on_card: bool = false,
        copying: f64 = 0,
        waiting: f64 = 0,
        engine: film_card.Engine = undefined,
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
        pub fn paramList(r: *const Self) []model.Param(f32) {
            return r.m.params;
        }
        pub fn layerCount(r: *const Self) usize {
            return r.m.blocks.len;
        }

        /// Does the whole run; the last line is the caller's when it fails.
        pub fn go(r: *Self, from: ?u64) Error!void {
            defer {
                r.settle() catch {};
                r.card.close();
                r.map.close();
                r.config.close();
                r.rows_file.close();
                r.held_file.close();
                r.events.close();
            }
            if (memory_now()) |free| r.memory.limit = free -| (1 << 30);
            r.phase("starting", "Reading the settings");
            try r.settings();
            // The file is only looked at; the clips are prepared for its kind.
            try r.open();
            r.phase("loading_data", "Reading the rows");
            if (!try r.data()) return r.bye();
            r.phase("loading_model", "Reading the weights");
            try r.fill();
            if (r.look() != .go_on) return r.bye();
            r.phase("preparing", "Making room for the training");
            try r.train(from);
            // The numbers of the clips are large, and nobody asks again.
            if (r.wish == .go_on) r.prepared.base.clear();
        }
        /// Something of the film engine or of the preparation went wrong.
        fn trouble(r: *Self, e: anyerror) Error {
            return switch (e) {
                error.Stopped => error.Stopped,
                error.NotEnoughMemory => error.NotEnoughMemory,
                error.NotEnoughSpace => error.NotEnoughSpace,
                error.NoRows => r.refuse("None of the clips can be read. Windows must be able to play them, and they must be five pictures long or longer"),
                error.NoReader => r.refuse("This Windows has no Media Foundation, which reads films. The N editions need the Media Feature Pack"),
                error.NoNumber => r.refuse("The model made numbers that are none out of a clip or a caption: its files are damaged"),
                error.OutOfMemory => r.refuse("The graphics card has too little free memory to prepare the clips. Close other programs that use it, or choose smaller clips"),
                error.NoDriver, error.NoCard, error.TooOld => r.refuse("Clips are prepared on an NVIDIA card of the RTX 30 series or newer, and there is none"),
                error.WrongModel => blk: {
                    r.why = std.fmt.bufPrint(&r.said, "{s} is not the file it should be, or it is damaged: {s}", .{ gen.weights.file_name, gen.weights.misfit }) catch "A file of the model is not what it should be";
                    break :blk error.Refused;
                },
                else => blk: {
                    const more = if (e == files.trouble_error) files.trouble else @errorName(e);
                    r.why = std.fmt.bufPrint(&r.said, "The clips could not be prepared: {s}", .{clip(more, 800)}) catch "The clips could not be prepared";
                    break :blk error.Refused;
                },
            };
        }

        // ── Getting ready ───────────────────────────────────────────────────

        fn keep(r: *Self, v: Json, comptime what: []const u8) Error![]const u8 {
            const room = try r.memory.take(u8, v.raw.len + 1);
            const text = v.text(room) catch return r.refuse(what ++ " cannot be read");
            // Without escapes it lies in the file, which may be closed before.
            if (text.ptr != room.ptr) @memcpy(room[0..text.len], text);
            return room[0..text.len];
        }
        /// A file of the model: what the studio says, what an adapter was made
        /// with, or the first name that is there.
        fn find(r: *Self, given: Json, before: Json, folder: []const u8, names: []const []const u8, comptime what: []const u8) Error![]const u8 {
            if (given.there()) return r.keep(given, "The name of a file of the model");
            if (before.there()) {
                const at = try r.keep(before, "The name of a file of the model");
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
            return r.refuse(what);
        }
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
            const is_file = std.ascii.endsWithIgnoreCase(id, ".gguf") or std.ascii.endsWithIgnoreCase(id, ".safetensors");
            const home = if (is_file) std.fs.path.dirname(id) orelse "." else id;
            s.transformer = if (is_file) id else try r.find(.{}, .{}, id, &.{ "transformer.gguf", "transformer.safetensors" }, "The model's folder holds no transformer.gguf");
            s.names = .{
                .vae = try r.find(given.get("vae"), before.get("vae"), home, &.{"vae.safetensors"}, "The file vae.safetensors is missing beside the model"),
                .vae_config = try r.find(given.get("vae_config"), before.get("vae_config"), home, &.{"vae.json"}, "The file vae.json is missing beside the model"),
                .text = try r.find(given.get("text_encoder"), before.get("text_encoder"), home, &.{"text_encoder.gguf"}, "The file text_encoder.gguf is missing beside the model: the encoder of UMT5-XXL in the GGUF format"),
                .pieces = try r.find(given.get("pieces"), before.get("pieces"), home, &.{"spiece.model"}, "The file spiece.model is missing beside the model: the pieces of words that UMT5 knows"),
            };

            const t = all.get("training");
            if (t.get("method").there() and !t.get("method").is("lora") and !t.get("method").is("qlora")) return r.refuse("A film model learns with an adapter: choose LoRA");
            if (t.get("limit").is("epochs")) s.epochs = t.get("epochs").float() orelse 10;
            if (s.epochs) |e| if (!(e > 0 and e <= 1e6)) return r.refuse("The number of passes must be above 0");
            s.steps = whole(t, "max_steps", 0);
            const named = if (t.get("optimizer").there()) t.get("optimizer").word() else "adamw_8bit";
            const paged = std.mem.endsWith(u8, named, "_paged");
            const plain = named[0 .. named.len - if (paged) "_paged".len else 0];
            s.kind = if (std.mem.eql(u8, plain, "adamw")) .full else if (std.mem.eql(u8, plain, "adamw_8bit")) .eight else if (std.mem.eql(u8, plain, "lion_8bit")) .lion else return r.refuse("This optimizer cannot be used for clips yet");
            // Lion's steps are longer: each number moves by the whole rate.
            s.rate = number(t, "learning_rate", if (s.kind == .lion) 2e-5 else 1e-4);
            s.states_away = if (t.get("offload_optimizer").yes(false)) .yes else if (paged) .short else .no;
            if (t.get("schedule").there()) s.schedule = std.meta.stringToEnum(optimizer.Schedule, t.get("schedule").word()) orelse return r.refuse("This schedule cannot be used yet");
            s.lines = @max(1, whole(t, "batch_size", 1)) * @max(1, whole(t, "accumulation", 1));
            if (s.lines > 4096) return r.refuse("A step can take 4096 clips at most");
            s.warmup = whole(t, "warmup_steps", 0);
            s.decay = number(t, "weight_decay", 0.001);
            s.beta1 = number(t, "beta1", 0.9);
            s.beta2 = number(t, "beta2", if (s.kind == .lion) 0.99 else 0.999);
            s.max_gradient = number(t, "max_gradient", 1);
            s.seed = whole(t, "seed", 42);
            if (t.get("devices").there() and !t.get("devices").is("auto") and !t.get("devices").is("one")) return r.refuse("A run uses one graphics card");
            s.save_every = whole(t, "save_every", 0);
            s.aside = t.get("save_aside").yes(false);
            s.keep = @intCast(whole(t, "keep_checkpoints", 2));
            s.evaluate_every = number(t, "evaluate_every", 0);
            s.patience = whole(t, "patience", 0);
            s.budget = @intFromFloat(std.math.clamp(number(t, "memory_budget", 0), 0, 1024) * (1 << 30));
            if (t.get("offload").there()) s.offload = std.meta.stringToEnum(@TypeOf(s.offload), t.get("offload").word()) orelse return r.refuse("This way to keep layers in RAM is not known");
            s.offload_layers = whole(t, "offload_layers", 8);
            s.prefetch = @min(8, whole(t, "prefetch", 2));
            s.log_every = @max(1, whole(all.get("logging"), "log_every", 1));
            s.event_files = all.get("logging").get("event_files").yes(false);

            const l = all.get("lora");
            s.rank = @intCast(whole(l, "lora_rank", 16));
            if (s.rank < 1 or s.rank > 512) return r.refuse("The rank must be 1 to 512");
            s.alpha = number(l, "lora_alpha", @floatFromInt(s.rank));
            if (!(s.alpha > 0)) return r.refuse("Alpha must be above 0");
            s.dropout = number(l, "lora_dropout", 0);
            if (!(s.dropout >= 0 and s.dropout < 1)) return r.refuse("Dropout must be at least 0 and below 1");
            s.plus = number(l, "lora_plus", 0);
            if (l.get("lora_kind").there() and !l.get("lora_kind").is("lora")) return r.refuse("Film models learn with the plain kind of adapter, LoRA");
            var modules = l.get("lora_modules").items();
            while (modules.next()) |x| {
                if (x.is("feed_forward")) s.forward = true else if (!x.is("attention")) return r.refuse("The layers of a film model are named attention and feed_forward");
            }
            try r.about(all.get("films"), before);
        }
        /// The settings that only films have.
        fn about(r: *Self, p: Json, before: Json) Error!void {
            const s = &r.s;
            s.levels.shift = number(p, "shift", 5);
            if (!(s.levels.shift > 0 and s.levels.shift <= 100)) return r.refuse("The shift must be above 0 and at most 100");
            if (p.get("levels").there()) s.levels.spread = std.meta.stringToEnum(picture_flow.Levels.Spread, p.get("levels").word()) orelse return r.refuse("This spread of the levels of noise is not known");
            const precision = p.get("precision");
            if (precision.there() and !precision.is("auto")) s.bits = if (precision.is("file")) .own else if (precision.is("4")) .four else if (precision.is("6")) .six else if (precision.is("8")) .eight else if (precision.is("16")) .sixteen else return r.refuse("The model can lie on the card as its file has it, or in 4, 6, 8 or 16 bits");
            if (p.get("folder").there()) s.folder = try r.keep(p.get("folder"), "The folder of the clips") else s.folder = r.folder;
            if (p.get("trigger").there()) s.trigger = std.mem.trim(u8, try r.keep(p.get("trigger"), "The trigger"), " \t\r\n");
            if (!p.get("trigger").there() and before.get("trigger").there()) s.trigger = try r.keep(before.get("trigger"), "The adapter's trigger");
            const side = whole(p, "side", 512);
            if (side < least_side or side > most_side or side % 32 != 0) return r.refuse("The side of the clips must be 128 to 928 pixels and a multiple of 32");
            const frames = whole(p, "frames", 17);
            if (frames < film_prepare.least_frames or frames > film_prepare.most_frames or frames % 4 != 1) return r.refuse("A clip must be 5 to 81 pictures long, and one more than a multiple of 4");
            const parts = whole(p, "pieces", 1);
            if (parts < 1 or parts > film_prepare.most_pieces) return r.refuse("Of each film 1 to 16 pieces can be learned from");
            var b: [4096]u8 = undefined;
            const kept = try r.path(&b, "prepared");
            const room = try r.memory.take(u8, kept.len);
            @memcpy(room, kept);
            s.how = .{ .frames = @intCast(frames), .pieces = @intCast(parts), .base = .{ .folder = room, .side = @intCast(side), .shapes = p.get("shapes").yes(true), .mirror = p.get("mirror").yes(false), .silent = number(p, "caption_dropout", 0) } };
            if (!(s.how.base.silent >= 0 and s.how.base.silent <= 1)) return r.refuse("The share of clips without their caption must be 0 to 1");
        }
        /// Looks at the model that learns: what it is, not yet its numbers.
        fn open(r: *Self) Error!void {
            const s = &r.s;
            gen.weights.file_name = "The film model";
            r.map = try files.Map.open(s.transformer);
            film_load.open(&r.weights, r.map.bytes, try r.memory.take(safetensors.TensorInfo, video.files.max_tensors), try r.memory.take(u8, 256 << 10)) catch |e| return r.trouble(e);
            const shape = film_load.shapeOf(&r.weights) catch |e| return r.trouble(e);
            r.kind = .of(&shape);
            s.how.speed = film_load.Kind.speed(r.kind);
            r.m = .{ .shape = shape, .pool = r.pool, .scale = @floatCast(s.alpha / @as(f64, @floatFromInt(s.rank))) };
        }
        /// Its numbers, and new adapters.
        fn fill(r: *Self) Error!void {
            const s = &r.s;
            if (r.kind == null) r.log("warning", "This film model is none of those that this was made for: Wan 2.2 TI2V 5B and Wan 2.1 T2V 1.3B. It is tried nevertheless", .{});
            gen.weights.file_name = "The film model";
            film_load.fill(&r.m, &r.memory, &r.weights) catch |e| return r.trouble(e);
            if (s.adapter.len == 0) {
                film_load.adapters(&r.m, &r.memory, s.rank, random.keyOf(s.seed, &.{40}), s.forward) catch |e| return r.trouble(e);
                return;
            }
            gen.weights.file_name = "The adapter";
            var map = try files.Map.open(s.adapter);
            defer map.close();
            const index = safetensors.Index.parse(map.bytes, try r.memory.take(safetensors.TensorInfo, 1024)) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
            film_load.finished(&r.m, &r.memory, &index) catch |e| return r.trouble(e);
            s.rank = r.m.rank;
            s.alpha = @floatFromInt(s.rank);
            r.log("info", "It goes on with the adapter as it is: rank {d}, {d} layers. The settings for new adapters are not used, except dropout and LoRA+", .{ s.rank, r.m.params.len / 2 });
        }
        /// Rows, clips and captions. False: the run was stopped.
        fn data(r: *Self) Error!bool {
            const s = &r.s;
            var b: [4096]u8 = undefined;
            r.rows_file = try files.Map.open(try r.path(&b, "rows.jsonl"));
            const held_path = try r.path(&b, "rows-evaluation.jsonl");
            if (s.evaluate_every > 0 and files.exists(held_path)) r.held_file = try files.Map.open(held_path);
            var parts: [2]picture_rows.Rows = @splat(.{});
            for (&parts, [_][]const u8{ r.rows_file.bytes, r.held_file.bytes }, 0..) |*x, text, i| x.read(&r.memory, text, s.folder, s.trigger) catch |e| switch (e) {
                error.NoRows => if (i == 0) return r.refuse("None of the rows names a clip"),
                error.NoCaption => return r.refuse("Some clips have no caption. Write what they show, or give a trigger: the word that will call what is learned"),
                error.NotEnoughMemory => return error.NotEnoughMemory,
            };
            const count = parts[0].list.len;
            const list = try r.memory.take(picture_rows.Row, count + parts[1].list.len);
            @memcpy(list[0..count], parts[0].list);
            @memcpy(list[count..], parts[1].list);
            if (parts[0].skipped > 0) r.log("warning", "{d} rows name no clip and are left out", .{parts[0].skipped});
            if (parts[0].bare > 0) r.log("info", "{d} clips have no caption: the trigger stands for it", .{parts[0].bare});
            if (parts[0].led > 0) r.log("info", "The trigger was put before {d} captions", .{parts[0].led});

            r.coder.open(r.pool, &s.names) catch |e| return r.trouble(e);
            const p = &r.prepared.base;
            {
                defer r.coder.close();
                if (r.coder.channels != r.m.shape.deep or r.coder.word_width != r.m.shape.word_width) return r.refuse("The model and the files that prepare its clips do not belong together");
                r.coder.expect((picture_rows.Sizes.on(s.how.base.side, s.how.base.shapes, 2 * r.coder.factor) orelse return r.refuse("The side of the clips must be 128 to 928 pixels and a multiple of 32")).list[0], s.how.frames);
                r.prepared.make(&r.memory, &r.coder, list, &s.how, .{ .context = r, .step = preparing }) catch |e| {
                    if (e == error.Stopped) return false;
                    return r.trouble(e);
                };
            }
            const f = &p.found;
            while (r.learned < p.pictures.len and p.pictures[r.learned].row < count) r.learned += 1;
            if (r.learned == 0) return r.trouble(error.NoRows);
            r.log("info", "{d} clips to learn from, {d} held out; {d} captions; {d} of all these had to be worked out", .{ r.learned, p.pictures.len - r.learned, p.words.len, f.made });
            if (f.bad > 0) r.log("warning", "{d} films cannot be used. The first is {s}: {s}", .{ f.bad, clip(f.first_bad, 500), f.why });
            if (f.small > 0) r.log("warning", "{d} films are smaller than what they are learned at, and had to be enlarged", .{f.small});
            if (r.prepared.short > 0) r.log("info", "{d} clips are shorter than {d} pictures, and are learned from as they are", .{ r.prepared.short, s.how.frames });
            if (f.cut > 0) r.log("warning", "{d} captions are too long: the model reads their first {d} words and parts of words", .{ f.cut, r.coder.most_words });
            var hash: Sha256 = .init();
            hash.update(r.config.bytes);
            hash.update(r.rows_file.bytes);
            hash.update(r.held_file.bytes);
            hash.update(std.mem.asBytes(&p.mark()));
            const digest = hash.final();
            r.head.fingerprint = std.mem.readInt(u64, digest[0..8], .little);
            return true;
        }
        fn preparing(raw: *anyopaque, part: picture_prepare.Watch.Part, done: usize, total: usize) bool {
            const r: *Self = @ptrCast(@alignCast(raw));
            const now = r.studio.now(r.studio.context);
            if (now -% r.told >= 500 or done == total) {
                r.told = now;
                r.say("{{\"type\":\"phase\",\"phase\":\"preparing\",\"message\":\"{s}\",\"done\":{d},\"total\":{d}}}", .{ switch (part) {
                    .pictures => "Turning the clips into numbers",
                    .captions => "Reading the captions",
                }, done, total });
            }
            return r.look() != .go_on;
        }

        // ── The training ────────────────────────────────────────────────────

        fn tokensOf(r: *const Self, i: usize) usize {
            const p = &r.prepared;
            return p.frames[i] * (p.base.sizeOf(i).pixels() / (4 * p.base.factor * p.base.factor));
        }
        fn train(r: *Self, from: ?u64) Error!void {
            const s = &r.s;
            const m = &r.m;
            const b_ = &r.prepared.base;
            const params = m.params;
            const patch = m.shape.patch();
            var tokens: usize = 0;
            for (0..b_.pictures.len) |i| tokens = @max(tokens, r.tokensOf(i));
            m.stop = .{ .context = r, .ask = enough };
            const why = r.toCard(tokens) catch |e| return if (e == error.Stopped) r.bye() else if (e == error.Refused) error.Refused else r.blame(@errorCast(e));
            if (!r.on_card) {
                try m.prepare(&r.memory, tokens, true, s.dropout > 0);
                if (m.shape.width >= 1024) r.log("warning", "The processor does the work ({s}): a step takes many minutes", .{why});
            }
            r.states = try r.memory.take(optimizer.State, params.len);
            var numbers: usize = 0;
            for (r.states, params, 0..) |*x, *q, i| {
                if (r.on_card and r.engine.plan.states_away) {
                    const at = r.engine.stateRoom(i);
                    @memset(at, 0);
                    x.* = .over(s.kind, at, q.w.len);
                } else x.* = try .init(s.kind, &r.memory, q.w.len);
                numbers += q.w.len;
            }
            r.flow = try .init(&r.memory, tokens, patch, 0);
            r.latents = try r.memory.take(f32, tokens * patch);
            r.tokens = try r.memory.take(f32, tokens * patch);
            r.words = try r.memory.take(f32, b_.most_words * b_.word_width);
            var order = try picture_rows.Order.init(&r.memory, s.seed, @intCast(s.lines), b_.size_of[0..r.learned]);
            const total = if (s.epochs) |e| @max(1, @as(u64, @intFromFloat(@ceil(e * @as(f64, @floatFromInt(order.steps.len)) - 1e-6)))) else if (s.steps > 0) s.steps else picture_rows.usualSteps(r.learned, s.lines);
            const has_held = b_.pictures.len > r.learned and s.evaluate_every > 0;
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
                r.log("info", "{d} numbers learn, on the {s}, with {d} MB of its memory and {d} MB of RAM", .{ numbers, r.card.name, r.engine.d.used >> 20, r.memory.used >> 20 });
            } else r.log("info", "{d} numbers learn, on the processor ({s}), with {d} MB of memory", .{ numbers, why, r.memory.used >> 20 });
            r.log("info", "{d} steps make a round through all clips; levels of noise with a shift of {d}", .{ order.steps.len, s.levels.shift });
            r.say("{{\"type\":\"begin\",\"step\":{d},\"total\":{d}}}", .{ r.head.step, total });
            if (s.event_files) {
                var b: [4096]u8 = undefined;
                const at = try r.path(&b, "events");
                if (!files.exists(at) and !files.makeFolder(at)) return error.FolderProblem;
                try r.events.open(at, r.head.step);
            }
            r.phase("training", "");

            var watch: Watch = .{ .high = 5 };
            var saved: ?u64 = from;
            while (r.head.step < total) {
                const began = r.studio.now(r.studio.context);
                const step = r.head.step + 1;
                if (r.on_card) r.engine.forget() catch |e| return r.blame(e) else for (params) |*q| @memset(q.g, 0);
                const which = order.at(step - 1);
                const one = 1 / @as(f64, @floatFromInt(which.len));
                const level_key = random.keyOf(s.seed, &.{ 43, step });
                var loss: f64 = 0;
                var seen: u64 = 0;
                for (which, 0..) |i, k| {
                    if (r.look() == .stop) return r.bye();
                    const item = try r.lookAt(i, random.keyOf(s.seed, &.{ 41, step, k }), s.levels.draw(level_key, k, which.len));
                    const how: film_model.How = .{ .dropout = s.dropout, .key = random.keyOf(s.seed, &.{ 44, step, k }) };
                    loss += one * (r.pass(&item, one, &how) catch |e| {
                        if (e != error.Stopped) return r.blame(e);
                        // What is saved is the last whole step.
                        return if (r.wish == .stop) r.bye() else r.finish(saved);
                    });
                    seen += item.frames * item.high * item.wide;
                }
                var square: f64 = 0;
                if (r.on_card) square = r.engine.square() catch |e| return r.blame(e) else for (params) |*q| {
                    square += optimizer.square(r.pool, q.g);
                }
                const length = @sqrt(square);
                const rate = s.rate * optimizer.rate(s.schedule, step, total, s.warmup);
                switch (watch.look(loss, length)) {
                    .fine => {
                        const cut = if (s.max_gradient > 0 and length > s.max_gradient) s.max_gradient / length else 1;
                        for (params, r.states, 0..) |*q, *x, i| {
                            const how: optimizer.How = .{ .step = step, .rate = if (q.group == .second_factor and s.plus > 0) rate * s.plus else rate, .decay = s.decay, .beta1 = s.beta1, .beta2 = s.beta2, .scale = cut, .seed = s.seed };
                            if (r.on_card) r.engine.update(i, &how) catch |e| return r.blame(e) else x.update(r.pool, q.w, q.g, &how, i);
                        }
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
                    r.phase("training", "");
                }
            }
            if (r.wish == .stop) return r.bye();
            return r.finish(saved);
        }
        /// Clip `i` with its caption and noise. The key decides the noise,
        /// whether it is turned round and whether its caption is left out.
        fn lookAt(r: *Self, i: usize, key: u64, level: f64) Error!picture_flow.Look {
            const p = &r.prepared.base;
            const size = p.sizeOf(i);
            const frames = r.prepared.frames[i];
            const n = r.tokensOf(i) * r.m.shape.patch();
            p.latentsOf(i, key, r.latents[0..n]) catch |e| return r.trouble(e);
            const high = size.high / p.factor;
            const wide = size.wide / p.factor;
            toTokens(r.latents[0..n], frames, high, wide, p.channels, r.tokens[0..n]);
            const count = p.wordsOf(i, key, r.words) catch |e| return r.trouble(e);
            return .{ .frames = frames, .high = high / 2, .wide = wide / 2, .picture = r.tokens[0..n], .words = r.words[0 .. count * p.word_width], .level = level, .key = random.mix(key, 42) };
        }
        fn pass(r: *Self, item: *const picture_flow.Look, share: f64, how: ?*const film_model.How) card_parts.Error!f64 {
            return if (r.on_card) r.flow.pass(&r.engine, item, share, how) else r.flow.pass(&r.m, item, share, how);
        }
        /// The loss of clips held out, always at the same levels with the
        /// same noise.
        fn evaluation(r: *Self) Error!f64 {
            const n: usize = @min(most_held, r.prepared.base.pictures.len - r.learned);
            var loss: f64 = 0;
            for (0..n) |i| for (0..held_levels) |k| {
                const item = try r.lookAt(r.learned + i, random.keyOf(r.s.seed, &.{ 45, i, k }), r.s.levels.fixed(k, held_levels));
                loss += r.pass(&item, 1, null) catch |e| return r.blame(e);
            };
            return loss / @as(f64, @floatFromInt(n * held_levels));
        }
        /// The run goes to the card when there is one that holds it. Otherwise
        /// the text says why not.
        fn toCard(r: *Self, tokens: usize) (card_parts.Error || error{Refused})![]const u8 {
            const s = &r.s;
            const m = &r.m;
            if (r.where == .processor) return "as it was told to";
            if (film_card.refusal(&m.shape)) |why| return r.stay("{s}", .{why});
            r.card.open() catch |e| return r.stay("{s}", .{switch (e) {
                error.NoDriver, error.NoCard => "there is no NVIDIA card with its driver",
                error.TooOld => "the NVIDIA card is older than the RTX 30 series",
                else => r.card.trouble(),
            }});
            var room = (r.card.free() catch 0) -| run_parts.card_reserve;
            if (s.budget > 0) room = @min(room, s.budget);
            try m.prepareStart(&r.memory, tokens);
            const e = &r.engine;
            try e.init(&r.memory, m, .{ .tokens = tokens, .bits = s.bits orelse .own, .ahead = if (s.prefetch == 0) 4 else @intCast(s.prefetch), .dropout = s.dropout > 0, .states = s.kind });
            if (s.states_away == .yes or (s.states_away == .short and e.d.used > room)) {
                try e.putStatesAway();
                r.log("info", "The optimizer's memories wait in RAM ({d} MB)", .{e.state_bytes >> 20});
            }
            const whole_run = e.d.used;
            if (s.offload == .count) try e.putAway(@intCast(@min(s.offload_layers, m.blocks.len)));
            if (e.d.used > room and (s.offload != .auto or !try e.fit(room))) {
                const need = e.d.used;
                r.card.close();
                return r.stay("the run needs {d} MB of graphics memory and {d} MB can be had; {s}smaller or shorter clips, a lower rank or fewer bits need less", .{ need >> 20, room >> 20, if (s.offload == .auto) "" else "more layers in RAM, " });
            }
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
                if (e.plan.away > 0) r.log("info", "{d} of {d} layers wait in RAM ({d} MB): all of them would need {d} MB of graphics memory, and {d} MB can be had", .{ e.plan.away, m.blocks.len, (e.plan.away * e.layer_bytes) >> 20, whole_run >> 20, room >> 20 });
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

        /// The adapter as the model's makers name its parts, which ComfyUI and
        /// our own film engine read. Its strength is multiplied into it, so that
        /// 1 is right everywhere. The run ends with this: the weights are changed.
        pub fn result(r: *Self) Error!void {
            const params = r.m.params;
            const list = try r.memory.take(files.Tensor, params.len);
            var need: u64 = 1 << 20;
            for (list, params) |*t, *q| {
                if (q.group == .second_factor) for (q.w) |*w| {
                    w.* *= r.m.scale;
                };
                t.* = .{ .name = q.name, .shape = .{ q.rows, q.cols }, .numbers = q.w };
                need += t.size();
            }
            var b: [4096]u8 = undefined;
            var f: files.Folder = .{};
            try f.begin(try r.path(&b, "result"), need);
            errdefer f.drop();
            try files.writeTensors(&f, adapter_file, list, try r.memory.take(u8, 4096 + params.len * 200));
            const s = &r.s;
            const n = &s.names;
            try f.file("about.json", std.fmt.bufPrint(&r.text, "{{\"kind\":\"film-lora\",\"family\":\"{s}\",\"base\":\"{f}\",\"vae\":\"{f}\",\"vae_config\":\"{f}\",\"text_encoder\":\"{f}\",\"pieces\":\"{f}\",\"trigger\":\"{f}\",\"rank\":{d},\"alpha\":{d},\"side\":{d},\"frames\":{d},\"steps\":{d}}}", .{ if (r.kind) |k| k.id() else "wan", Escaped{ .text = s.transformer }, Escaped{ .text = n.vae }, Escaped{ .text = n.vae_config }, Escaped{ .text = n.text }, Escaped{ .text = n.pieces }, Escaped{ .text = s.trigger }, s.rank, s.alpha, s.how.base.side, s.how.frames, r.head.step }) catch return error.PathTooLong);
            try f.finish();
        }
    };
}
/// Latents [frame][high][wide][channel] to tokens [frame][high/2][wide/2][2][2][channel].
pub fn toTokens(places: []const f32, frames: usize, high: usize, wide: usize, channels: usize, out: []f32) void {
    var to: usize = 0;
    for (0..frames) |f| for (0..high / 2) |y| for (0..wide / 2) |x| for (0..4) |place| {
        const at = ((f * high + 2 * y + place / 2) * wide + 2 * x + place % 2) * channels;
        @memcpy(out[to..][0..channels], places[at..][0..channels]);
        to += channels;
    };
}

/// Stands for the two models that prepare clips.
const Tiny = struct {
    channels: usize = 4,
    factor: usize = 16,
    word_width: usize = 12,
    most_words: usize = 20,
    marks: [2]u64 = .{ 1, 2 },

    fn open(c: *Tiny, _: *Pool, _: *const film_coder.Coder.Names) error{Stopped}!void {
        c.* = .{};
    }
    fn expect(_: *Tiny, _: picture_rows.Size, _: usize) void {}
    fn close(_: *Tiny) void {}
    /// The mean of each place's colours over the first picture of a frame.
    pub fn clip(_: *Tiny, rgb: []const u8, frames: usize, high: usize, wide: usize, out: []f32) error{Stopped}!void {
        @memset(out, 0);
        for (0..film_prepare.deep(frames)) |f| for (0..high) |y| for (0..wide) |x| for (0..4) |c| {
            const v = rgb[((f * 4 * high + y) * wide + x) * 3 + c % 3];
            out[((f * (high / 16) + y / 16) * (wide / 16) + x / 16) * 4 + c] += (@as(f32, @floatFromInt(v)) / 127.5 - 1) / 256;
        };
    }
    pub fn words(c: *Tiny, text: []const u8, out: []f32) error{Stopped}!struct { count: usize, cut: bool } {
        const n: usize = @min(c.most_words, text.len + 1);
        for (out[0 .. n * c.word_width], 0..) |*x, i| x.* = @floatCast(random.unit(text.len, i) - 0.5);
        return .{ .count = n, .cut = n < text.len + 1 };
    }
};

test "latents to tokens" {
    var places: [2 * 2 * 4 * 2]f32 = undefined;
    for (&places, 0..) |*x, i| x.* = @floatFromInt(i);
    var got: [places.len]f32 = undefined;
    toTokens(&places, 2, 2, 4, 2, &got);
    // The first token: places 0 and 1 of the first line, then of the second.
    try std.testing.expectEqualSlices(f32, &.{ 0, 1, 2, 3, 8, 9, 10, 11 }, got[0..8]);
    try std.testing.expectEqual(16, got[16]);
}
test "a run on clips: checkpoints, going on, the result's names" {
    const t = std.testing;
    const S = struct {
        const set = "train-film-run-test";
        var place: []const u8 = set;
        var pool: Pool = .{};
        var run: Run(Tiny) = undefined;
        var said: [256 << 10]u8 = undefined;
        var n: usize = 0;
        var clock: u64 = 0;
        var kept: [1 << 20]u8 = undefined;
        var header: [64 << 10]u8 = undefined;
        var numbers: [1 << 20]f32 = undefined;
        var list: [96]files.Tensor = undefined;
        var names: [96][64]u8 = undefined;
        var count: usize = 0;
        var used: usize = 0;
        var film: video.movie.Movie = .{};
        var rgb: [192 * 128 * 3]u8 = undefined;

        fn say(_: *anyopaque, line: []const u8) void {
            if (n + line.len + 1 > said.len) return;
            @memcpy(said[n..][0..line.len], line);
            said[n + line.len] = '\n';
            n += line.len + 1;
        }
        fn ask(_: *anyopaque) run_parts.Wish {
            return .go_on;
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
        fn told(what: []const u8) usize {
            return std.mem.count(u8, said[0..n], what);
        }
        fn clean() void {
            var b: [200]u8 = undefined;
            for (0..10) |i| files.removeFolder(std.fmt.bufPrint(&b, set ++ "/checkpoints/{d}", .{i}) catch unreachable) catch {};
            for ([_][]const u8{ "/checkpoints", "/more/checkpoints", "/more/result", "/more/prepared", "/more", "/result", "/prepared", "/model", "" }) |x| files.removeFolder(std.fmt.bufPrint(&b, set ++ "{s}", .{x}) catch unreachable) catch {};
        }
        fn add(comptime format: []const u8, args: anytype, rows: usize, cols: usize, size: f32, around: f32) void {
            const x = numbers[used..][0 .. rows * @max(cols, 1)];
            for (x, 0..) |*v, i| v.* = @as(f32, @floatCast(random.unit(count, i) - 0.5)) * size + around;
            list[count] = .{ .name = std.fmt.bufPrint(&names[count], format, args) catch unreachable, .shape = .{ rows, cols }, .dims = if (cols == 0) 1 else 2, .numbers = x };
            used += x.len;
            count += 1;
        }
        fn both(comptime name: []const u8, out: usize, in: usize) void {
            add(name ++ ".weight", .{}, out, in, 0.2, 0);
            add(name ++ ".bias", .{}, out, 0, 0.1, 0);
        }
        /// As the model's makers name it, two blocks.
        fn write(f: *files.Folder) !void {
            const w = 128;
            both("patch_embedding", w, 16);
            list[0].shape = .{ w, 4 };
            list[0].more = &.{ 1, 2, 2 };
            both("text_embedding.0", w, 12);
            both("text_embedding.2", w, w);
            both("time_embedding.0", w, 8);
            both("time_embedding.2", w, w);
            both("time_projection.1", 6 * w, w);
            add("head.modulation", .{}, 2, w, 0.2, 0);
            both("head.head", 16, w);
            for (0..2) |l| {
                for (0..10) |k| {
                    const what = ([_][]const u8{ "self_attn.q", "self_attn.k", "self_attn.v", "self_attn.o", "cross_attn.q", "cross_attn.k", "cross_attn.v", "cross_attn.o", "ffn.0", "ffn.2" })[k];
                    const out: usize = if (k == 8) 64 else w;
                    add("blocks.{d}.{s}.weight", .{ l, what }, out, if (k == 9) 64 else w, 0.2, 0);
                    add("blocks.{d}.{s}.bias", .{ l, what }, out, 0, 0.1, 0);
                }
                for ([_][]const u8{ "self_attn.norm_q", "self_attn.norm_k", "cross_attn.norm_q", "cross_attn.norm_k", "norm3" }) |what| add("blocks.{d}.{s}.weight", .{ l, what }, w, 0, 0.1, 1);
                add("blocks.{d}.norm3.bias", .{l}, w, 0, 0.1, 0);
                add("blocks.{d}.modulation", .{l}, 6, w, 0.3, 0.1);
            }
            try files.writeTensors(f, "transformer.safetensors", list[0..count], &header);
        }
        /// So many pictures, each lighter than the one before.
        fn record(name: []const u8, wide: u32, high: u32, pictures: usize) !void {
            film.open(name, wide, high, 16, &.{}) catch return error.SkipZigTest;
            for (0..pictures) |i| {
                const bytes = rgb[0 .. @as(usize, wide) * high * 3];
                for (bytes, 0..) |*x, k| x.* = @truncate(i * 8 + k / 400);
                try film.add(bytes);
            }
            try film.finish();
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
            \\{"format":"sbai-training","version":1,"model":{"id":"train-film-run-test/model","local":true,"vae":"none","vae_config":"none","text_encoder":"none","pieces":"none"},
            \\"dataset":{"form":"films"},
            \\"training":{"max_steps":4,"learning_rate":0.01,"batch_size":2,"warmup_steps":2,"schedule":"linear","optimizer":"adamw","save_every":2,"keep_checkpoints":0,"evaluate_every":0.5,"seed":5},
            \\"lora":{"lora_rank":4,"lora_alpha":2,"lora_dropout":0.1,"lora_modules":["attention","feed_forward"]},
            \\"films":{"side":128,"frames":9,"pieces":2,"mirror":true,"caption_dropout":0.2,"trigger":"zork"}}
        );
        try f.file("c.mp4", "no film");
        try f.file("rows.jsonl", "{\"clip\":\"a.mp4\",\"text\":\"a grey thing\"}\n{\"clip\":\"b.mp4\"}\n{\"clip\":\"c.mp4\",\"text\":\"x\"}\n");
        try f.file("rows-evaluation.jsonl", "{\"clip\":\"b.mp4\",\"text\":\"another\"}\n");
        try f.finish();
        try S.record(S.set ++ "/a.mp4", 192, 128, 20);
        try S.record(S.set ++ "/b.mp4", 128, 128, 7);
        var m: files.Folder = .{};
        try m.begin(S.set ++ "/model", 0);
        try S.write(&m);
        try m.finish();
    }
    try t.expect(isWanted(S.set) and !isWanted(S.set ++ "/model"));

    try S.go(null);
    try t.expect(S.told("\"type\":\"step\"") == 4 and S.told("\"type\":\"evaluation\"") == 2 and S.told("\"type\":\"checkpoint\"") == 2);
    // Two pieces of the long film and one of the short one, which is cut to
    // five pictures.
    try t.expect(S.told("3 clips to learn from, 1 held out") == 1 and S.told("1 films cannot be used") == 1 and S.told("2 clips are shorter than 9 pictures") == 1);
    try t.expect(std.mem.endsWith(u8, S.said[0..S.n], "{\"type\":\"done\",\"stopped\":false,\"result\":\"result\"}\n"));
    try t.expect(!files.exists(S.set ++ "/prepared"));
    const at = S.set ++ "/result/pytorch_lora_weights.safetensors";
    var len: usize = 0;
    {
        var map = try files.Map.open(at);
        defer map.close();
        len = map.bytes.len;
        @memcpy(S.kept[0..len], map.bytes);
        var storage: [64]safetensors.TensorInfo = undefined;
        const index = try safetensors.Index.parse(map.bytes, &storage);
        try t.expectEqual(2 * 10 * 2, index.tensors.len);
        const down = index.find("diffusion_model.blocks.0.self_attn.o.lora_A.weight").?;
        const up = index.find("diffusion_model.blocks.1.ffn.0.lora_B.weight").?;
        try t.expect(down.shape[0] == 4 and down.shape[1] == 128 and up.shape[0] == 64 and up.shape[1] == 4);
        var sum: f64 = 0;
        for (0..up.size) |i| sum += @abs(try index.view(up.name).?.floatAt(i));
        try t.expect(sum > 0 and std.math.isFinite(sum));
    }
    // From the second step on: the same bits.
    try S.go(2);
    try t.expect(S.told("\"type\":\"step\"") == 2);
    {
        var map = try files.Map.open(at);
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
    // Going on with that adapter: a step that moves nothing gives the same file.
    {
        var f: files.Folder = .{};
        try f.begin(S.set ++ "/more", 0);
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-film-run-test/result","adapter":true,"local":true,"vae":"none","vae_config":"none","text_encoder":"none","pieces":"none"},
            \\"dataset":{"form":"films"},"training":{"max_steps":1,"learning_rate":0,"optimizer":"adamw"},"lora":{"lora_rank":8},
            \\"films":{"side":128,"frames":5,"folder":"train-film-run-test"}}
        );
        try f.file("rows.jsonl", "{\"clip\":\"a.mp4\"}\n");
        try f.finish();
    }
    S.place = S.set ++ "/more";
    defer S.place = S.set;
    try S.go(null);
    try t.expect(S.told("rank 4, 20 layers") == 1);
    var map = try files.Map.open(S.set ++ "/more/result/pytorch_lora_weights.safetensors");
    defer map.close();
    try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
}
