//! One run on pictures from its folder to its result, as run.sig's on texts:
//! the same lines, checkpoints and way to go on. An adapter for Z-Image, the
//! full model or the shortened Turbo, learns what the pictures show.
//!
//! `Coder` turns pictures and captions into numbers, and numbers back into
//! pictures: picture_coder.sig's, or a small one for the tests.
const std = @import("std");
const gen = @import("image_gen");
const png = @import("png_encode");
const safetensors = @import("safetensors");
const Pool = @import("task_pool").Pool;
const Sha256 = @import("sha256").Sha256;
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const memory_now = @import("memory.sig").free;
const card = @import("card.sig");
const card_parts = @import("card_parts.sig");
const checkpoint = @import("checkpoint.sig");
const files = @import("files.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const picture_card = @import("picture_card.sig");
const picture_coder = @import("picture_coder.sig");
const picture_flow = @import("picture_flow.sig");
const picture_load = @import("picture_load.sig");
const picture_model = @import("picture_model.sig");
const picture_prepare = @import("picture_prepare.sig");
const picture_rows = @import("picture_rows.sig");
const picture_sample = @import("picture_sample.sig");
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
pub const form = "pictures";
/// What `--hello` says about pictures.
pub const abilities =
    \\{"form":"pictures","models":["z-image","z-image-turbo"],"adapters":true,"parameters":{"method":["lora"],"limit":true,"max_steps":true,"epochs":true,"learning_rate":true,"optimizer":["adamw_8bit","adamw","adamw_8bit_paged","adamw_paged","lion_8bit","lion_8bit_paged"],"offload_optimizer":true,"schedule":["linear","cosine","constant_with_warmup","constant"],"batch_size":true,"accumulation":true,"warmup_steps":true,"weight_decay":true,"beta1":true,"beta2":true,"max_gradient":true,"seed":true,"memory_budget":true,"save_every":true,"save_aside":true,"keep_checkpoints":true,"evaluate_every":true,"patience":true,"offload":["off","auto","count"],"offload_layers":true,"prefetch":true,"lora_rank":true,"lora_alpha":true,"lora_dropout":true,"lora_plus":true,"lora_modules":["attention","feed_forward","refiners"],"log_every":true,"event_files":true,"trigger":true,"side":true,"shapes":true,"mirror":true,"caption_dropout":true,"levels":["even","middle"],"shift":true,"precision":["auto","file","4","6","8","16"],"sample_prompts":4,"sample_every":true,"sample_side":true,"sample_steps":true,"sample_seed":true,"guidance":true}}
;

/// Does the run in this folder ask for pictures?
pub fn isWanted(folder: []const u8) bool {
    var b: [4096]u8 = undefined;
    var map = files.Map.open(files.join(&b, folder, "config.json") catch return false) catch return false;
    defer map.close();
    return Json.parse(map.bytes).get("dataset").get("form").is(form);
}

/// As diffusers names it.
const adapter_file = "pytorch_lora_weights.safetensors";
const most_prompts = 4;
/// Pictures held out that an evaluation looks at, each at some levels.
const most_held = 16;
const held_levels = 4;
const most_pieces = 16;

const Settings = struct {
    transformer: []const u8 = "",
    vae: []const u8 = "",
    coder: []const u8 = "",
    /// The file of an adapter to go on with.
    adapter: []const u8 = "",
    which: picture_coder.Which = .unknown,
    // Pictures.
    folder: []const u8 = "",
    trigger: []const u8 = "",
    how: picture_prepare.How = undefined,
    levels: picture_flow.Levels = .{},
    /// Null: what is best for the file.
    bits: ?picture_card.Bits = null,
    // Samples.
    sample_every: u64 = 0,
    sample: picture_sample.Way = .{},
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
    where: picture_load.Where = .{},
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
        prepared: picture_prepare.Prepared = .{},
        /// So many of the pictures are learned from; the others are held out.
        learned: usize = 0,
        told: u64 = 0,
        maps: [most_pieces]files.Map = @splat(.{}),
        gguf: gen.weights.Gguf = .{},
        m: picture_model.Model(f32) = undefined,
        flow: picture_flow.Flow(f32) = undefined,
        latents: []f32 = &.{},
        tokens: []f32 = &.{},
        words: []f32 = &.{},
        sampler: picture_sample.Sampler = undefined,
        /// The numbers of the empty prompt.
        empty: []f32 = &.{},
        pixels: []f32 = &.{},
        rgba: []u8 = &.{},
        png: []u8 = &.{},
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
        engine: picture_card.Engine = undefined,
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
                for (&r.maps) |*x| x.close();
                r.config.close();
                r.rows_file.close();
                r.held_file.close();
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
            // The numbers of the pictures are large, and nobody asks again.
            if (r.wish == .go_on) r.prepared.clear();
        }
        /// Something of the image engine or of the preparation went wrong.
        fn trouble(r: *Self, e: anyerror) Error {
            return switch (e) {
                error.Stopped => error.Stopped,
                error.NotEnoughMemory => error.NotEnoughMemory,
                error.NotEnoughSpace => error.NotEnoughSpace,
                error.NoRows => r.refuse("None of the pictures can be read. PNG, JPEG, WebP and BMP files can be learned from"),
                error.NoNumber => r.refuse("The model made numbers that are none out of a picture or a caption: its files are damaged"),
                error.OutOfMemory => r.refuse("The graphics card has too little free memory to prepare the pictures. Close other programs that use it, or choose smaller pictures"),
                error.NoDriver, error.NoCard, error.TooOld => r.refuse("Pictures are prepared on an NVIDIA card of the RTX 30 series or newer, and there is none"),
                error.WrongModel => blk: {
                    r.why = std.fmt.bufPrint(&r.said, "{s} is not the file it should be, or it is damaged: {s}", .{ gen.weights.file_name, gen.weights.misfit }) catch "A file of the model is not what it should be";
                    break :blk error.Refused;
                },
                else => blk: {
                    const more = if (e == files.trouble_error) files.trouble else @errorName(e);
                    r.why = std.fmt.bufPrint(&r.said, "The pictures could not be prepared: {s}", .{clip(more, 800)}) catch "The pictures could not be prepared";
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
            var home = if (is_file) std.fs.path.dirname(id) orelse "." else id;
            // Of diffusers' folders the one above holds the other files.
            if (std.mem.eql(u8, std.fs.path.basename(home), "transformer")) home = std.fs.path.dirname(home) orelse ".";
            s.transformer = if (is_file) id else try r.find(.{}, .{}, id, &.{ "transformer.gguf", "transformer", "diffusion_pytorch_model.safetensors", "diffusion_pytorch_model-00001-of-00002.safetensors" }, "The model's folder holds no transformer.gguf and no folder transformer");
            s.vae = try r.find(given.get("vae"), before.get("vae"), home, &.{ "vae.safetensors", "vae/diffusion_pytorch_model.safetensors" }, "The file vae.safetensors is missing beside the model");
            s.coder = try r.find(given.get("text_encoder"), before.get("text_encoder"), home, &.{"text_encoder.gguf"}, "The file text_encoder.gguf is missing beside the model: Qwen3-4B in the GGUF format");
            s.which = .of(id);
            if (s.which == .unknown and given.get("label").there()) s.which = .of(given.get("label").word());

            const t = all.get("training");
            if (t.get("method").there() and !t.get("method").is("lora") and !t.get("method").is("qlora")) return r.refuse("A picture model learns with an adapter: choose LoRA");
            if (t.get("limit").is("epochs")) s.epochs = t.get("epochs").float() orelse 10;
            if (s.epochs) |e| if (!(e > 0 and e <= 1e6)) return r.refuse("The number of passes must be above 0");
            s.steps = whole(t, "max_steps", 0);
            const named = if (t.get("optimizer").there()) t.get("optimizer").word() else "adamw_8bit";
            const paged = std.mem.endsWith(u8, named, "_paged");
            const plain = named[0 .. named.len - if (paged) "_paged".len else 0];
            s.kind = if (std.mem.eql(u8, plain, "adamw")) .full else if (std.mem.eql(u8, plain, "adamw_8bit")) .eight else if (std.mem.eql(u8, plain, "lion_8bit")) .lion else return r.refuse("This optimizer cannot be used for pictures yet");
            // Lion's steps are longer: each number moves by the whole rate.
            s.rate = number(t, "learning_rate", if (s.kind == .lion) 2e-5 else 1e-4);
            s.states_away = if (t.get("offload_optimizer").yes(false)) .yes else if (paged) .short else .no;
            if (t.get("schedule").there()) s.schedule = std.meta.stringToEnum(optimizer.Schedule, t.get("schedule").word()) orelse return r.refuse("This schedule cannot be used yet");
            s.lines = @max(1, whole(t, "batch_size", 1)) * @max(1, whole(t, "accumulation", 1));
            if (s.lines > 4096) return r.refuse("A step can take 4096 pictures at most");
            s.warmup = whole(t, "warmup_steps", 0);
            s.decay = number(t, "weight_decay", 0.001);
            s.beta1 = number(t, "beta1", 0.9);
            s.beta2 = number(t, "beta2", if (s.kind == .lion) 0.99 else 0.999);
            s.max_gradient = number(t, "max_gradient", 1);
            s.seed = whole(t, "seed", 42);
            if (t.get("devices").there() and !t.get("devices").is("auto") and !t.get("devices").is("one")) return r.refuse("A run on pictures uses one graphics card. Choose one card, or leave the choice to the engine");
            r.which = run_parts.firstCard(t) orelse return r.refuse("One of the chosen graphics cards has a name that is not known");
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
            if (l.get("lora_kind").there() and !l.get("lora_kind").is("lora")) return r.refuse("Picture models learn with the plain kind of adapter, LoRA");
            var modules = l.get("lora_modules").items();
            while (modules.next()) |x| {
                if (x.is("feed_forward")) s.where.forward = true else if (x.is("refiners")) s.where.refiners = true else if (!x.is("attention")) return r.refuse("The layers of a picture model are named attention, feed_forward and refiners");
            }
            try r.about(all.get("pictures"), before, home);
        }
        /// The settings that only pictures have.
        fn about(r: *Self, p: Json, before: Json, home: []const u8) Error!void {
            const s = &r.s;
            var b: [4096]u8 = undefined;
            // The studio's file knows; otherwise what the model's own say.
            var own: f64 = if (s.which == .base) 6 else 3;
            for ([_][]const u8{ "scheduler_config.json", "scheduler/scheduler_config.json" }) |name| {
                const at = try files.join(&b, home, name);
                if (!files.exists(at)) continue;
                var map = try files.Map.open(at);
                defer map.close();
                own = number(Json.parse(map.bytes), "shift", own);
                break;
            }
            if (!(own > 0)) own = 3;
            s.levels.shift = number(p, "shift", own);
            if (!(s.levels.shift > 0 and s.levels.shift <= 100)) return r.refuse("The shift must be above 0 and at most 100");
            if (p.get("levels").there()) s.levels.spread = std.meta.stringToEnum(picture_flow.Levels.Spread, p.get("levels").word()) orelse return r.refuse("This spread of the levels of noise is not known");
            const precision = p.get("precision");
            if (precision.there() and !precision.is("auto")) s.bits = if (precision.is("file")) .own else if (precision.is("4")) .four else if (precision.is("6")) .six else if (precision.is("8")) .eight else if (precision.is("16")) .sixteen else return r.refuse("The model can lie on the card as its file has it, or in 4, 6, 8 or 16 bits");
            if (p.get("folder").there()) s.folder = try r.keep(p.get("folder"), "The folder of the pictures") else s.folder = r.folder;
            if (p.get("trigger").there()) s.trigger = std.mem.trim(u8, try r.keep(p.get("trigger"), "The trigger"), " \t\r\n");
            if (!p.get("trigger").there() and before.get("trigger").there()) s.trigger = try r.keep(before.get("trigger"), "The adapter's trigger");
            const side = whole(p, "side", 1024);
            if (picture_rows.Sizes.of(@intCast(side), true) == null) return r.refuse("The side of the pictures must be 64 to 2048 pixels and a multiple of 16");
            const kept = try r.path(&b, "prepared");
            const room = try r.memory.take(u8, kept.len);
            @memcpy(room, kept);
            s.how = .{ .folder = room, .side = @intCast(side), .shapes = p.get("shapes").yes(true), .mirror = p.get("mirror").yes(false), .silent = number(p, "caption_dropout", 0) };
            if (!(s.how.silent >= 0 and s.how.silent <= 1)) return r.refuse("The share of pictures without their caption must be 0 to 1");

            s.sample_every = whole(p, "sample_every", 0);
            const prompts = try r.memory.take([]const u8, most_prompts);
            var n: usize = 0;
            var it = p.get("sample_prompts").items();
            while (it.next()) |x| {
                if (n == most_prompts) return r.refuse("There can be 4 prompts for samples at most");
                prompts[n] = try r.keep(x, "A prompt for samples");
                n += 1;
            }
            if (s.sample_every == 0 or n == 0) {
                s.sample_every = 0;
                return;
            }
            s.how.prompts = prompts[0..n];
            const full = s.which == .base;
            s.sample = .{ .side = @intCast(whole(p, "sample_side", 512)), .steps = @intCast(whole(p, "sample_steps", if (full) 28 else 8)), .shift = own, .guidance = number(p, "guidance", if (full) 4 else 1), .seed = whole(p, "sample_seed", 42) };
            const w = &s.sample;
            if (w.side < 64 or w.side > 1024 or w.side % 16 != 0) return r.refuse("The side of the samples must be 64 to 1024 pixels and a multiple of 16");
            if (w.steps < 1 or w.steps > picture_sample.most_steps) return r.refuse("Samples take 1 to 50 steps");
            if (!(w.guidance >= 1 and w.guidance <= 20)) return r.refuse("The guidance of the samples must be 1 to 20");
            s.how.silence = w.guidance != 1;
        }
        /// Rows, pictures and captions. False: the run was stopped.
        fn data(r: *Self) Error!bool {
            const s = &r.s;
            var b: [4096]u8 = undefined;
            r.rows_file = try files.Map.open(try r.path(&b, "rows.jsonl"));
            const held_path = try r.path(&b, "rows-evaluation.jsonl");
            if (s.evaluate_every > 0 and files.exists(held_path)) r.held_file = try files.Map.open(held_path);
            var parts: [2]picture_rows.Rows = @splat(.{});
            for (&parts, [_][]const u8{ r.rows_file.bytes, r.held_file.bytes }, 0..) |*x, text, i| x.read(&r.memory, text, s.folder, s.trigger) catch |e| switch (e) {
                error.NoRows => if (i == 0) return r.refuse("None of the rows names a picture"),
                error.NoCaption => return r.refuse("Some pictures have no caption. Write what they show, or give a trigger: the word that will call what is learned"),
                error.NotEnoughMemory => return error.NotEnoughMemory,
            };
            const count = parts[0].list.len;
            const list = try r.memory.take(picture_rows.Row, count + parts[1].list.len);
            @memcpy(list[0..count], parts[0].list);
            @memcpy(list[count..], parts[1].list);
            if (parts[0].skipped > 0) r.log("warning", "{d} rows name no picture and are left out", .{parts[0].skipped});
            if (parts[0].bare > 0) r.log("info", "{d} pictures have no caption: the trigger stands for it", .{parts[0].bare});
            if (parts[0].led > 0) r.log("info", "The trigger was put before {d} captions", .{parts[0].led});

            const sizes = picture_rows.Sizes.of(s.how.side, s.how.shapes).?;
            r.coder.open(r.pool, s.vae, s.coder, sizes.list[0]) catch |e| return r.trouble(e);
            const p = &r.prepared;
            {
                defer r.coder.close();
                p.make(&r.memory, &r.coder, list, &s.how, .{ .context = r, .step = preparing }) catch |e| {
                    if (e == error.Stopped) return false;
                    return r.trouble(e);
                };
            }
            const f = &p.found;
            while (r.learned < p.pictures.len and p.pictures[r.learned].row < count) r.learned += 1;
            if (r.learned == 0) return r.trouble(error.NoRows);
            r.log("info", "{d} pictures to learn from, {d} held out; {d} captions; {d} of all these had to be worked out", .{ r.learned, p.pictures.len - r.learned, p.words.len, f.made });
            if (f.bad > 0) r.log("warning", "{d} pictures cannot be used. The first is {s}: {s}", .{ f.bad, clip(f.first_bad, 500), f.why });
            if (f.small > 0) r.log("warning", "{d} pictures are smaller than what they are learned at, and had to be enlarged", .{f.small});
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
                    .pictures => "Turning the pictures into numbers",
                    .captions => "Reading the captions",
                }, done, total });
            }
            return r.look() != .go_on;
        }
        /// The model that learns, and its new adapters.
        fn open(r: *Self) Error!void {
            const s = &r.s;
            if (s.which.warning()) |text| r.log("warning", "{s}", .{text});
            gen.weights.file_name = "The picture model";
            var b: [4096]u8 = undefined;
            var shape: picture_model.Shape = .{};
            const inner = std.fs.path.dirname(s.transformer) orelse ".";
            const is_folder = files.isOwnFolder(s.transformer);
            for ([_][2][]const u8{ .{ if (is_folder) s.transformer else inner, "config.json" }, .{ inner, "transformer_config.json" } }) |x| {
                const at = try files.join(&b, x[0], x[1]);
                if (!files.exists(at)) continue;
                var map = try files.Map.open(at);
                defer map.close();
                shape = picture_load.shapeOf(Json.parse(map.bytes)) orelse return r.refuse("This picture model is of a kind that cannot be trained here: Z-Image and Z-Image-Turbo can");
                break;
            }
            var source: picture_load.Source = .{};
            if (std.ascii.endsWithIgnoreCase(s.transformer, ".gguf")) {
                r.maps[0] = try files.Map.open(s.transformer);
                r.gguf.open(r.maps[0].bytes) catch |e| return r.trouble(e);
                source.gguf = &r.gguf;
            } else source.pieces = try r.openPieces(if (is_folder) s.transformer else null);
            r.m = .{ .shape = shape, .pool = r.pool, .scale = @floatCast(s.alpha / @as(f64, @floatFromInt(s.rank))) };
            picture_load.fill(&r.m, &r.memory, &source) catch |e| return r.trouble(e);
            if (s.adapter.len == 0) {
                picture_load.adapters(&r.m, &r.memory, s.rank, random.keyOf(s.seed, &.{40}), s.where) catch |e| return r.trouble(e);
                return;
            }
            gen.weights.file_name = "The adapter";
            var map = try files.Map.open(s.adapter);
            defer map.close();
            const index = safetensors.Index.parse(map.bytes, try r.memory.take(safetensors.TensorInfo, 1024)) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
            picture_load.finished(&r.m, &r.memory, &index) catch |e| return r.trouble(e);
            s.rank = r.m.rank;
            s.alpha = @floatFromInt(s.rank);
            r.log("info", "It goes on with the adapter as it is: rank {d}, {d} layers. The settings for new adapters are not used, except dropout and LoRA+", .{ s.rank, r.m.params.len / 2 });
        }
        /// One safetensors file, or the numbered ones of diffusers.
        fn openPieces(r: *Self, folder: ?[]const u8) Error![]const safetensors.Index {
            const list = try r.memory.take(safetensors.Index, most_pieces);
            var b: [4096]u8 = undefined;
            var name: [80]u8 = undefined;
            const first = r.s.transformer;
            const home = folder orelse std.fs.path.dirname(first) orelse ".";
            var single = first;
            if (folder != null) single = try files.join(&b, home, "diffusion_pytorch_model.safetensors");
            const numbered = std.mem.indexOf(u8, single, "-00001-of-") != null or !files.exists(single);
            var count: usize = 1;
            if (numbered) {
                count = for (2..most_pieces + 1) |n| {
                    var c: [4096]u8 = undefined;
                    if (files.exists(try files.join(&c, home, pieceName(&name, 1, n)))) break n;
                } else return r.refuse("The model's folder holds no weights that can be read: diffusion_pytorch_model.safetensors is missing");
            }
            for (list[0..count], r.maps[0..count], 1..) |*x, *map, i| {
                var c: [4096]u8 = undefined;
                map.* = try files.Map.open(if (numbered) try files.join(&c, home, pieceName(&name, i, count)) else single);
                x.* = safetensors.Index.parse(map.bytes, try r.memory.take(safetensors.TensorInfo, 1024)) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
            }
            return list[0..count];
        }
        fn pieceName(room: *[80]u8, i: usize, of: usize) []const u8 {
            return std.fmt.bufPrint(room, "diffusion_pytorch_model-{d:0>5}-of-{d:0>5}.safetensors", .{ i, of }) catch unreachable;
        }

        // ── The training ────────────────────────────────────────────────────

        fn train(r: *Self, from: ?u64) Error!void {
            const s = &r.s;
            const m = &r.m;
            const p = &r.prepared;
            const params = m.params;
            const samples = s.sample_every > 0;
            const patch = picture_flow.patch;
            if (m.shape.word_width != p.word_width or m.shape.patch != patch) return r.refuse("The model and the files that prepare its pictures do not belong together");
            var tokens: usize = 0;
            for (0..p.pictures.len) |i| tokens = @max(tokens, p.sizeOf(i).pixels() / 256);
            const most = if (samples) @max(tokens, s.sample.tokens()) else tokens;
            m.stop = .{ .context = r, .ask = enough };
            const why = r.toCard(most) catch |e| return if (e == error.Stopped) r.bye() else if (e == error.Refused) error.Refused else r.blame(@errorCast(e));
            if (!r.on_card) {
                try m.prepare(&r.memory, most, p.most_words, true, s.dropout > 0);
                if (m.shape.width >= 1024) r.log("warning", "The processor does the work ({s}): a step takes minutes", .{why});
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
            r.latents = try r.memory.take(f32, most * patch);
            r.tokens = try r.memory.take(f32, tokens * patch);
            r.words = try r.memory.take(f32, p.most_words * p.word_width);
            var painter: Coder.Painter = .{};
            defer painter.close();
            if (samples) {
                painter.open(s.vae) catch |e| return r.trouble(e);
                r.sampler = try .init(&r.memory, s.sample);
                if (s.how.silence) {
                    const room = try r.memory.take(f32, p.most_words * p.word_width);
                    r.empty = room[0 .. (p.numbersOf(p.silence, room) catch |e| return r.trouble(e)) * p.word_width];
                }
                const places = s.sample.side * s.sample.side;
                r.pixels = try r.memory.take(f32, places * 3);
                r.rgba = try r.memory.take(u8, places * 4);
                r.png = try r.memory.take(u8, png.maxSize(s.sample.side, s.sample.side));
            }
            var order = try picture_rows.Order.init(&r.memory, s.seed, @intCast(s.lines), p.size_of[0..r.learned]);
            const total = if (s.epochs) |e| @max(1, @as(u64, @intFromFloat(@ceil(e * @as(f64, @floatFromInt(order.steps.len)) - 1e-6)))) else if (s.steps > 0) s.steps else picture_rows.usualSteps(r.learned, s.lines);
            const has_held = p.pictures.len > r.learned and s.evaluate_every > 0;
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
            r.log("info", "{d} steps make a round through all pictures; levels of noise with a shift of {d}", .{ order.steps.len, s.levels.shift });
            r.say("{{\"type\":\"begin\",\"step\":{d},\"total\":{d}}}", .{ r.head.step, total });
            if (s.event_files) {
                var b: [4096]u8 = undefined;
                const at = try r.path(&b, "events");
                if (!files.exists(at) and !files.makeFolder(at)) return error.FolderProblem;
                try r.events.open(at, r.head.step);
            }
            if (samples and from == null) r.drawSamples(&painter) catch |e| return if (e == error.Stopped) r.bye() else e;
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
                    const how: picture_model.How = .{ .dropout = s.dropout, .key = random.keyOf(s.seed, &.{ 44, step, k }) };
                    loss += one * (r.pass(&item, one, &how) catch |e| {
                        if (e != error.Stopped) return r.blame(e);
                        // What is saved is the last whole step.
                        return if (r.wish == .stop) r.bye() else r.finish(saved);
                    });
                    seen += item.high * item.wide;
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
                // After the checkpoint, so that a wish to stop costs nothing.
                if (samples and (step % s.sample_every == 0 or step == total)) {
                    r.drawSamples(&painter) catch |e| {
                        if (e != error.Stopped) return e;
                        if (r.wish == .stop) return r.bye();
                        break;
                    };
                    r.phase("training", "");
                }
            }
            if (r.wish == .stop) return r.bye();
            return r.finish(saved);
        }
        /// Picture `i` with its caption and noise. The key decides the noise,
        /// whether it is turned round and whether its caption is left out.
        fn lookAt(r: *Self, i: usize, key: u64, level: f64) Error!picture_flow.Look {
            const p = &r.prepared;
            const size = p.sizeOf(i);
            const n = size.pixels() / 256 * picture_flow.patch;
            p.latentsOf(i, key, r.latents[0..n]) catch |e| return r.trouble(e);
            picture_flow.toTokens(r.latents[0..n], size.high / 8, size.wide / 8, r.tokens[0..n]);
            const count = p.wordsOf(i, key, r.words) catch |e| return r.trouble(e);
            return .{ .high = size.high / 16, .wide = size.wide / 16, .picture = r.tokens[0..n], .words = r.words[0 .. count * p.word_width], .level = level, .key = random.mix(key, 42) };
        }
        fn pass(r: *Self, item: *const picture_flow.Look, share: f64, how: ?*const picture_model.How) card_parts.Error!f64 {
            return if (r.on_card) r.flow.pass(&r.engine, item, share, how) else r.flow.pass(&r.m, item, share, how);
        }
        /// The loss of pictures held out, always at the same levels with the
        /// same noise.
        fn evaluation(r: *Self) Error!f64 {
            const n: usize = @min(most_held, r.prepared.pictures.len - r.learned);
            var loss: f64 = 0;
            for (0..n) |i| for (0..held_levels) |k| {
                const item = try r.lookAt(r.learned + i, random.keyOf(r.s.seed, &.{ 45, i, k }), r.s.levels.fixed(k, held_levels));
                loss += r.pass(&item, 1, null) catch |e| return r.blame(e);
            };
            return loss / @as(f64, @floatFromInt(n * held_levels));
        }
        /// Draws a picture for each prompt into samples/<step>.
        fn drawSamples(r: *Self, painter: *Coder.Painter) Error!void {
            const s = &r.s;
            const p = &r.prepared;
            const side = s.sample.side;
            const began = r.studio.now(r.studio.context);
            r.phase("evaluating", "Drawing samples");
            var b: [4096]u8 = undefined;
            const all = try r.path(&b, "samples");
            if (!files.exists(all) and !files.makeFolder(all)) return error.FolderProblem;
            var c: [4096]u8 = undefined;
            var name: [40]u8 = undefined;
            var f: files.Folder = .{};
            try f.begin(try r.path(&c, std.fmt.bufPrint(&name, "samples/{d}", .{r.head.step}) catch unreachable), p.asked.len * r.png.len);
            errdefer f.drop();
            for (p.asked, 0..) |which, i| {
                const count = p.numbersOf(which, r.words) catch |e| return r.trouble(e);
                const words = r.words[0 .. count * p.word_width];
                const got = (if (r.on_card) r.sampler.draw(&r.engine, i, words, r.empty) else r.sampler.draw(&r.m, i, words, r.empty)) catch |e| return r.blame(e);
                const latents = r.latents[0..got.len];
                picture_flow.toPlaces(got, side / 8, side / 8, latents);
                painter.paint(r.pool, latents, side / 8, side / 8, r.pixels) catch |e| return r.trouble(e);
                for (0..side * side) |at| {
                    for (r.rgba[at * 4 ..][0..3], r.pixels[at * 3 ..][0..3]) |*o, v| {
                        // Numbers that are none must not pass for a picture.
                        if (std.math.isNan(v)) return error.NoNumber;
                        o.* = @intFromFloat(@round((std.math.clamp(v, -1, 1) + 1) * 127.5));
                    }
                    r.rgba[at * 4 + 3] = 255;
                }
                const n = png.encodeRGBA(r.rgba, side, side, r.png) catch return error.NotEnoughMemory;
                try f.file(std.fmt.bufPrint(&name, "{d}.png", .{i + 1}) catch unreachable, r.png[0..n]);
                if (r.look() == .stop) return error.Stopped;
            }
            try f.finish();
            r.say("{{\"type\":\"samples\",\"step\":{d},\"path\":\"samples/{d}\",\"count\":{d},\"ms\":{d}}}", .{ r.head.step, r.head.step, p.asked.len, r.studio.now(r.studio.context) -| began });
        }
        /// The run goes to the card when there is one that holds it. Otherwise
        /// the text says why not.
        fn toCard(r: *Self, tokens: usize) (card_parts.Error || error{Refused})![]const u8 {
            const s = &r.s;
            const m = &r.m;
            if (r.where == .processor) return "as it was told to";
            if (picture_card.refusal(&m.shape)) |why| return r.stay("{s}", .{why});
            r.card.openAt(r.which) catch |e| return r.stay("{s}", .{switch (e) {
                error.NoDriver, error.NoCard => "there is no NVIDIA card with its driver",
                error.TooOld => "the NVIDIA card is older than the RTX 30 series",
                else => r.card.trouble(),
            }});
            var room = (r.card.free() catch 0) -| run_parts.card_reserve;
            if (s.budget > 0) room = @min(room, s.budget);
            const words = r.prepared.most_words;
            try m.prepareStart(&r.memory, tokens, words);
            const e = &r.engine;
            try e.init(&r.memory, m, .{ .tokens = tokens, .words = words, .bits = s.bits orelse .own, .ahead = if (s.prefetch == 0) 4 else @intCast(s.prefetch), .dropout = s.dropout > 0, .states = s.kind });
            if (s.states_away == .yes or (s.states_away == .short and e.d.used > room)) {
                try e.putStatesAway();
                r.log("info", "The optimizer's memories wait in RAM ({d} MB)", .{e.state_bytes >> 20});
            }
            const whole_run = e.d.used;
            if (s.offload == .count) try e.putAway(@intCast(@min(s.offload_layers, m.blocks.len)));
            if (e.d.used > room and (s.offload != .auto or !try e.fit(room))) {
                const need = e.d.used;
                r.card.close();
                return r.stay("the run needs {d} MB of graphics memory and {d} MB can be had; {s}smaller pictures, a lower rank or fewer bits need less", .{ need >> 20, room >> 20, if (s.offload == .auto) "" else "more layers in RAM, " });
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

        /// The adapter as diffusers names it, which ComfyUI and our own image
        /// engine read as well. Its strength is multiplied into it, so that 1 is
        /// right everywhere. The run ends with this: the weights are changed.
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
            try f.file("about.json", std.fmt.bufPrint(&r.text, "{{\"kind\":\"picture-lora\",\"family\":\"z-image\",\"base\":\"{f}\",\"vae\":\"{f}\",\"text_encoder\":\"{f}\",\"turbo\":{},\"trigger\":\"{f}\",\"rank\":{d},\"alpha\":{d},\"side\":{d},\"steps\":{d}}}", .{ Escaped{ .text = s.transformer }, Escaped{ .text = s.vae }, Escaped{ .text = s.coder }, s.which == .turbo, Escaped{ .text = s.trigger }, s.rank, s.alpha, s.how.side, r.head.step }) catch return error.PathTooLong);
            try f.finish();
        }
    };
}

/// Stands for the two models that prepare pictures, and paints flat ones.
const Tiny = struct {
    channels: usize = 16,
    factor: usize = 8,
    word_width: usize = 12,
    most_words: usize = 20,
    marks: [2]u64 = .{ 1, 2 },

    fn open(c: *Tiny, _: *Pool, _: []const u8, _: []const u8, _: picture_rows.Size) error{Stopped}!void {
        c.* = .{};
    }
    fn close(_: *Tiny) void {}
    pub fn picture(_: *Tiny, rgb: []const f32, high: usize, wide: usize, out: []f32) error{Stopped}!void {
        @memset(out, 0);
        for (0..high) |y| for (0..wide) |x| for (0..16) |c| {
            out[(y / 8 * (wide / 8) + x / 8) * 16 + c] += rgb[(y * wide + x) * 3 + c % 3] / 64;
        };
    }
    pub fn words(c: *Tiny, text: []const u8, out: []f32) error{Stopped}!struct { count: usize, cut: bool } {
        const n: usize = @min(c.most_words, text.len + 1);
        for (out[0 .. n * c.word_width], 0..) |*x, i| x.* = @floatCast(random.unit(text.len, i) - 0.5);
        return .{ .count = n, .cut = n < text.len + 1 };
    }
    pub const Painter = struct {
        fn open(_: *Painter, _: []const u8) error{Stopped}!void {}
        fn close(_: *Painter) void {}
        fn paint(_: *Painter, _: *Pool, latents: []f32, _: usize, _: usize, out: []f32) error{Stopped}!void {
            for (out, 0..) |*o, i| o.* = latents[i % latents.len];
        }
    };
};

test "a run on pictures: samples, checkpoints, going on, the result's names" {
    const t = std.testing;
    const S = struct {
        const set = "train-picture-run-test";
        var place: []const u8 = set;
        var pool: Pool = .{};
        var run: Run(Tiny) = undefined;
        var said: [512 << 10]u8 = undefined;
        var n: usize = 0;
        var clock: u64 = 0;
        var stop_after: usize = std.math.maxInt(usize);
        var kept: [1 << 20]u8 = undefined;
        var header: [64 << 10]u8 = undefined;
        var numbers: [2 << 20]f32 = undefined;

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
            for ([_][]const u8{ "checkpoints", "samples" }) |kind| {
                for (0..10) |i| files.removeFolder(std.fmt.bufPrint(&b, set ++ "/{s}/{d}", .{ kind, i }) catch unreachable) catch {};
                files.removeFolder(std.fmt.bufPrint(&b, set ++ "/{s}", .{kind}) catch unreachable) catch {};
            }
            for ([_][]const u8{ "/more/checkpoints/1", "/more/checkpoints", "/more/result", "/more/prepared", "/more", "/result", "/prepared", "/model", "" }) |x| files.removeFolder(std.fmt.bufPrint(&b, set ++ "{s}", .{x}) catch unreachable) catch {};
        }
        /// A folder that is written into another.
        fn folder(name: []const u8) !files.Folder {
            var f: files.Folder = .{};
            try f.begin(name, 0);
            return f;
        }
        /// The kind of model that diffusers saves, with one block of each kind.
        fn model_(f: *files.Folder) !void {
            const w = 96;
            var list: [80]files.Tensor = undefined;
            var names: [80][64]u8 = undefined;
            var c: usize = 0;
            var at: usize = 0;
            const Add = struct {
                fn one(l: []files.Tensor, ns: [][64]u8, k: *usize, used: *usize, comptime format: []const u8, args: anytype, rows: usize, cols: usize, size: f32, around: f32) void {
                    const x = numbers[used.*..][0 .. rows * @max(cols, 1)];
                    for (x, 0..) |*v, i| v.* = @as(f32, @floatCast(random.unit(k.*, i) - 0.5)) * size + around;
                    l[k.*] = .{ .name = std.fmt.bufPrint(&ns[k.*], format, args) catch unreachable, .shape = .{ rows, cols }, .dims = if (cols == 0) 1 else 2, .numbers = x };
                    used.* += x.len;
                    k.* += 1;
                }
            };
            const one = Add.one;
            for ([_]struct { []const u8, usize, usize }{ .{ "all_x_embedder.2-1", w, 64 }, .{ "cap_embedder.1", w, 12 }, .{ "t_embedder.mlp.0", 1024, 256 }, .{ "t_embedder.mlp.2", 256, 1024 }, .{ "all_final_layer.2-1.adaLN_modulation.1", w, 256 }, .{ "all_final_layer.2-1.linear", 64, w } }) |x| {
                one(&list, &names, &c, &at, "{s}.weight", .{x[0]}, x[1], x[2], 0.3, 0);
                one(&list, &names, &c, &at, "{s}.bias", .{x[0]}, x[1], 0, 0.1, 0);
            }
            one(&list, &names, &c, &at, "x_pad_token", .{}, 1, w, 1, 0);
            one(&list, &names, &c, &at, "cap_pad_token", .{}, 1, w, 1, 0);
            one(&list, &names, &c, &at, "cap_embedder.0.weight", .{}, 12, 0, 0.1, 1);
            for ([_][]const u8{ "noise_refiner.0", "context_refiner.0", "layers.0" }, 0..) |block, i| {
                for ([_]struct { []const u8, usize, usize }{ .{ "attention.to_q", w, w }, .{ "attention.to_k", w, w }, .{ "attention.to_v", w, w }, .{ "attention.to_out.0", w, w }, .{ "feed_forward.w1", 256, w }, .{ "feed_forward.w2", w, 256 }, .{ "feed_forward.w3", 256, w } }) |x| one(&list, &names, &c, &at, "{s}.{s}.weight", .{ block, x[0] }, x[1], x[2], 0.3, 0);
                for ([_]struct { []const u8, usize }{ .{ "attention.norm_q", 48 }, .{ "attention.norm_k", 48 }, .{ "attention_norm1", w }, .{ "attention_norm2", w }, .{ "ffn_norm1", w }, .{ "ffn_norm2", w } }) |x| one(&list, &names, &c, &at, "{s}.{s}.weight", .{ block, x[0] }, x[1], 0, 0.1, 1);
                if (i == 1) continue;
                one(&list, &names, &c, &at, "{s}.adaLN_modulation.0.weight", .{block}, 4 * w, 256, 0.1, 0);
                one(&list, &names, &c, &at, "{s}.adaLN_modulation.0.bias", .{block}, 4 * w, 0, 0.1, 0);
            }
            // In two files, as the large one.
            try files.writeTensors(f, "diffusion_pytorch_model-00001-of-00002.safetensors", list[0 .. c / 2], &header);
            try files.writeTensors(f, "diffusion_pytorch_model-00002-of-00002.safetensors", list[c / 2 .. c], &header);
        }
    };
    try S.pool.start(3);
    defer S.pool.stop();
    S.clean();
    defer S.clean();
    {
        var f = try S.folder(S.set);
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-picture-run-test/model","local":true,"vae":"none","text_encoder":"none"},
            \\"dataset":{"form":"pictures"},
            \\"training":{"max_steps":6,"learning_rate":0.01,"batch_size":2,"warmup_steps":2,"schedule":"linear","optimizer":"adamw","save_every":3,"keep_checkpoints":0,"evaluate_every":0.5,"seed":5},
            \\"lora":{"lora_rank":4,"lora_alpha":2,"lora_dropout":0.1,"lora_modules":["attention","feed_forward","refiners"]},
            \\"pictures":{"side":64,"mirror":true,"caption_dropout":0.2,"trigger":"zork","sample_every":3,"sample_prompts":["zork at sea","a hat"],"sample_side":64,"sample_steps":2,"guidance":2}}
        );
        var rgba: [96 * 64 * 4]u8 = undefined;
        for (&rgba, 0..) |*x, i| x.* = if (i % 4 == 3) 255 else @truncate(i / 7 * (i % 4 + 1));
        var room: [64 << 10]u8 = undefined;
        try f.file("a.png", room[0..try png.encodeRGBA(&rgba, 96, 64, &room)]);
        try f.file("b.png", room[0..try png.encodeRGBA(&rgba, 64, 64, &room)]);
        try f.file("c.png", room[0..try png.encodeRGBA(&rgba, 64, 90, &room)]);
        try f.file("rows.jsonl", "{\"image\":\"a.png\",\"text\":\"a grey thing\"}\n{\"image\":\"b.png\"}\n{\"image\":\"none.png\",\"text\":\"x\"}\n");
        try f.file("rows-evaluation.jsonl", "{\"image\":\"c.png\",\"text\":\"another\"}\n");
        try f.finish();
        var m = try S.folder(S.set ++ "/model");
        try m.file("config.json", "{\"_class_name\":\"ZImageTransformer2DModel\",\"dim\":96,\"n_heads\":2,\"n_layers\":1,\"n_refiner_layers\":1,\"cap_feat_dim\":12,\"axes_dims\":[16,16,16],\"all_patch_size\":[2],\"in_channels\":16}");
        try S.model_(&m);
        try m.finish();
    }
    try t.expect(isWanted(S.set) and !isWanted(S.set ++ "/model"));

    try S.go(null);
    try t.expect(S.count("\"type\":\"step\"") == 6 and S.count("\"type\":\"evaluation\"") == 2 and S.count("\"type\":\"checkpoint\"") == 2);
    try t.expect(S.count("\"type\":\"samples\"") == 3 and S.count("1 pictures cannot be used") == 1);
    try t.expect(std.mem.endsWith(u8, S.said[0..S.n], "{\"type\":\"done\",\"stopped\":false,\"result\":\"result\"}\n"));
    try t.expect(files.exists(S.set ++ "/samples/0/2.png") and files.exists(S.set ++ "/samples/6/1.png") and !files.exists(S.set ++ "/prepared"));
    const at = S.set ++ "/result/pytorch_lora_weights.safetensors";
    var len: usize = 0;
    {
        var map = try files.Map.open(at);
        defer map.close();
        len = map.bytes.len;
        @memcpy(S.kept[0..len], map.bytes);
        var storage: [64]safetensors.TensorInfo = undefined;
        const index = try safetensors.Index.parse(map.bytes, &storage);
        try t.expectEqual(3 * 7 * 2, index.tensors.len);
        const down = index.find("transformer.layers.0.attention.to_out.0.lora_A.weight").?;
        const up = index.find("transformer.context_refiner.0.feed_forward.w2.lora_B.weight").?;
        try t.expect(down.shape[0] == 4 and down.shape[1] == 96 and up.shape[0] == 96 and up.shape[1] == 4);
        var sum: f64 = 0;
        for (0..up.size) |i| sum += @abs(try index.view(up.name).?.floatAt(i));
        try t.expect(sum > 0 and std.math.isFinite(sum));
    }

    // From the third step on: the same bits.
    try S.go(3);
    try t.expect(S.count("\"type\":\"step\"") == 3 and S.count("\"type\":\"samples\"") == 1);
    {
        var map = try files.Map.open(at);
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
    // Stopped after the first step: it is saved, and the numbers stay.
    S.stop_after = 1;
    defer S.stop_after = std.math.maxInt(usize);
    try S.go(null);
    try t.expect(S.count("\"stopped\":true,\"result\":\"result\"") == 1 and files.exists(S.set ++ "/checkpoints/1") and files.exists(S.set ++ "/prepared"));

    // Going on with that adapter: a step that moves nothing gives the same
    // file, whatever the settings say of new adapters.
    S.stop_after = std.math.maxInt(usize);
    {
        var map = try files.Map.open(at);
        defer map.close();
        len = map.bytes.len;
        @memcpy(S.kept[0..len], map.bytes);
        var f = try S.folder(S.set ++ "/more");
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-picture-run-test/result","adapter":true,"local":true,"vae":"none","text_encoder":"none"},
            \\"dataset":{"form":"pictures"},"training":{"max_steps":1,"learning_rate":0,"optimizer":"adamw"},"lora":{"lora_rank":8},
            \\"pictures":{"side":64,"folder":"train-picture-run-test"}}
        );
        try f.file("rows.jsonl", "{\"image\":\"b.png\"}\n");
        try f.finish();
    }
    S.place = S.set ++ "/more";
    defer S.place = S.set;
    try S.go(null);
    try t.expect(S.count("rank 4, 21 layers") == 1);
    {
        var map = try files.Map.open(S.set ++ "/more/result/pytorch_lora_weights.safetensors");
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
}
