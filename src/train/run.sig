//! One run from its folder to its result, after sbai's TRAINING.md: reads the
//! configuration and the rows, trains, tells what happens line by line, and
//! can go on from a checkpoint as if there had been no break.
const std = @import("std");
const Pool = @import("task_pool").Pool;
const Sha256 = @import("sha256").Sha256;
const quantize = @import("model_export").quantize;
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const memory_now = @import("memory.sig").free;
const card = @import("card.sig");
const card_model = @import("card_model.sig");
const checkpoint = @import("checkpoint.sig");
const files = @import("files.sig");
const jinja = @import("jinja.sig");
const load = @import("load.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const prefer = @import("prefer.sig");
const Events = @import("events.sig").Events;
const random = @import("random.sig");
const rows = @import("rows.sig");
const Watch = @import("watch.sig").Watch;
const words = @import("words.sig");

/// What `--hello` says this engine follows.
pub const abilities =
    \\{"type":"hello","protocol":1,"name":"sbai-train","version":"0.1","gguf":true,"adapters":true,"parameters":{"method":["qlora","lora","full","pretrain","preference"],"limit":true,"max_steps":true,"epochs":true,"context":true,"learning_rate":true,"embedding_learning_rate":true,"optimizer":["adamw_8bit","adamw"],"schedule":["linear","cosine","constant_with_warmup","constant"],"batch_size":true,"accumulation":true,"warmup_steps":true,"weight_decay":true,"beta1":true,"beta2":true,"max_gradient":true,"seed":true,"memory_budget":true,"recompute":["off","on","ram"],"packing":true,"answers_only":true,"label_smoothing":true,"embedding_noise":true,"save_every":true,"keep_checkpoints":true,"evaluate_every":true,"offload":["off","auto","count"],"offload_layers":true,"prefetch":true,"patience":true,"lora_rank":true,"lora_alpha":true,"lora_dropout":true,"preference_method":["dpo","orpo","kto"],"beta":true,"dpo_loss":["sigmoid","ipo","hinge"],"kto_loss":["kto","apo_zero_unpaired"],"kto_good":true,"kto_bad":true,"system_prompt":true,"devices":["auto","one"],"event_files":true,"lora_kind":["lora","rslora","dora","pissa","loftq"],"lora_plus":true,"lora_modules":true,"log_every":true}}
;

/// The way to the studio and back.
pub const Studio = struct {
    context: *anyopaque,
    say: *const fn (*anyopaque, line: []const u8) void,
    /// What the studio wants now.
    ask: *const fn (*anyopaque) Wish,
    /// Milliseconds of a clock that never goes back.
    now: *const fn (*anyopaque) u64,
};
pub const Wish = enum { go_on, stop, stop_and_save };
pub const Error = error{ Stopped, Refused, CameApart, NoNumber } || card.Error || load.Error || rows.Error || checkpoint.Error;

/// A step that began before the wish to stop may still end within this.
const patience_ms = 8000;
const F = load.F;

pub const Where = enum { best, card, processor };
/// Graphics memory that stays free for the screen.
const card_reserve = 256 << 20;
/// More stays free when the user asked to recompute.
const card_spare = 768 << 20;

const Settings = struct {
    form: rows.Form = .chat,
    /// The model's folder, or its GGUF file.
    folder: []const u8 = "",
    /// Of an adapter to go on with.
    adapter: []const u8 = "",
    prefer: ?prefer.Way = null,
    system: []const u8 = "",
    event_files: bool = false,
    want: load.Want = undefined,
    epochs: ?f64 = null,
    steps: u64 = 60,
    context: usize = 2048,
    rate: f64 = 2e-4,
    table_rate: f64 = 0,
    kind: optimizer.Kind = .eight,
    schedule: optimizer.Schedule = .linear,
    lines: u64 = 32,
    warmup: u64 = 5,
    decay: f64 = 0.001,
    beta1: f64 = 0.9,
    beta2: f64 = 0.999,
    max_gradient: f64 = 1,
    seed: u64 = 3407,
    recompute: model.Recompute = .on,
    packing: bool = true,
    answers_only: bool = true,
    smoothing: f64 = 0,
    noise: f64 = 0,
    dropout: f64 = 0,
    save_every: u64 = 0,
    keep: usize = 2,
    evaluate_every: f64 = 0,
    patience: u64 = 0,
    plus: f64 = 0,
    log_every: u64 = 1,
    /// Bytes of graphics memory at most; 0: all.
    budget: u64 = 0,
    offload: enum { off, auto, count } = .auto,
    offload_layers: u64 = 8,
    /// 0: found out while it runs.
    prefetch: u64 = 2,
};

pub const Run = struct {
    studio: Studio,
    memory: Memory = .{},
    pool: *Pool,
    folder: []const u8,
    where: Where = .best,
    s: Settings = .{},
    /// For people, when something went wrong.
    why: []const u8 = "",
    text: [64 << 10]u8 = undefined,
    reason: [600]u8 = undefined,
    said: [700]u8 = undefined,
    config: files.Map = .{},
    loaded: load.Loaded = .{},
    earlier: load.Earlier = .{},
    judge: prefer.Judge = undefined,
    /// Where the answers to other prompts are put together.
    other_room: rows.Room = undefined,
    good_of: []const bool = &.{},
    /// What the adapter is compared with.
    reference: model.With = .none,
    most: usize = 0,
    events: Events = .{},
    starts_said: u64 = 0,
    words: words.Words = .{},
    template: jinja.Template = .{},
    learn: rows.Rows = .{},
    held: rows.Rows = .{},
    states: []optimizer.State = &.{},
    best: [][]F = &.{},
    pieces: [][]u8 = &.{},
    header: []u8 = &.{},
    head: checkpoint.Head = .{ .fingerprint = 0 },
    card: card.Card = .{},
    gauge: ?card.Gauge = null,
    gauge_at: u64 = 0,
    on_card: bool = false,
    copying: f64 = 0,
    waiting: f64 = 0,
    engine: card_model.Engine = undefined,
    wish: Wish = .go_on,
    wish_at: u64 = 0,
    last_loss: f64 = 0,

    /// Does the whole run; the last line is the caller's when it fails.
    pub fn go(r: *Run, from: ?u64) Error!void {
        defer {
            r.card.close();
            r.loaded.close();
            r.earlier.close();
            r.config.close();
            r.events.close();
        }
        // Some memory stays for the rest of the computer.
        if (memory_now()) |free| r.memory.limit = free -| (1 << 30);
        r.phase("starting", "Reading the settings");
        try r.settings();
        r.phase("loading_model", "Reading the weights");
        r.loaded.open(&r.memory, r.pool, r.s.folder, r.s.want) catch |e| {
            if (e != error.NotEnoughMemory) r.why = r.loaded.why;
            return e;
        };
        r.s.context = @min(r.s.context, r.loaded.config.context);
        r.phase("loading_data", "Turning the rows into tokens");
        try r.data();
        if (r.look() != .go_on) return r.bye();
        r.phase("preparing", "Working out where the adapter begins");
        const ready = r.loaded.begin(r, starting) catch |e| {
            r.why = r.loaded.why;
            return e;
        };
        if (!ready) return r.bye();
        r.phase("preparing", "Making room for the training");
        try r.train(from);
    }

    // ── Speaking ────────────────────────────────────────────────────────

    fn say(r: *Run, comptime f: []const u8, args: anytype) void {
        r.studio.say(r.studio.context, std.fmt.bufPrint(&r.text, f, args) catch return);
    }
    fn phase(r: *Run, name: []const u8, message: []const u8) void {
        r.say("{{\"type\":\"phase\",\"phase\":\"{s}\",\"message\":\"{s}\"}}", .{ name, message });
    }
    fn log(r: *Run, level: []const u8, comptime f: []const u8, args: anytype) void {
        var b: [1000]u8 = undefined;
        r.say("{{\"type\":\"log\",\"level\":\"{s}\",\"text\":\"{f}\"}}", .{ level, Escaped{ .text = std.fmt.bufPrint(&b, f, args) catch return } });
    }
    fn look(r: *Run) Wish {
        if (r.gauge) |*g| {
            const now = r.studio.now(r.studio.context);
            if (now -% r.gauge_at >= 1000) {
                if (r.engine.plan.away > 0) r.sayLayers(@floatFromInt(@max(1, now -| r.gauge_at)));
                r.gauge_at = now;
                const x = g.read();
                r.say("{{\"type\":\"gpu\",\"index\":0{f}{f}{f}{f}{f}}}", .{
                    Member{ .name = "use", .x = x.use },         Member{ .name = "memory", .x = x.memory },             Member{ .name = "total", .x = x.total },
                    Member{ .name = "celsius", .x = x.celsius }, Member{ .name = "watts", .x = null, .real = x.watts },
                });
            }
        }
        if (r.wish != .stop) {
            const w = r.studio.ask(r.studio.context);
            if (w != .go_on and r.wish == .go_on) r.wish_at = r.studio.now(r.studio.context);
            if (w != .go_on) r.wish = w;
        }
        return r.wish;
    }
    /// About the layers in RAM, over the last `ms`.
    fn sayLayers(r: *Run, ms: f64) void {
        r.card.addTimes();
        const a = &r.card.aside;
        const e = &r.engine;
        const copying = @min(100, (a.copying - r.copying) * 100 / ms);
        const waiting = @min(100, (a.waiting - r.waiting) * 100 / ms);
        r.copying = a.copying;
        r.waiting = a.waiting;
        const all = r.loaded.model.shape.layers;
        r.say("{{\"type\":\"layers\",\"on_card\":{d},\"in_ram\":{d},\"copying\":{d:.0},\"running\":{d:.0},\"waiting\":{d:.0},\"pinned\":{d},\"ahead\":{d}}}", .{ all - e.plan.away, e.plan.away, copying, 100 - waiting, waiting, r.card.pinned_bytes, e.ahead });
        // The card had to wait: one more is fetched ahead.
        if (r.s.prefetch == 0 and waiting > 5 and e.ahead + 1 < e.slot_count) e.ahead += 1;
    }
    fn starting(raw: *anyopaque, done: usize, total: usize) bool {
        const r: *Run = @ptrCast(@alignCast(raw));
        const now = r.studio.now(r.studio.context);
        if (now -% r.starts_said >= 500) {
            r.starts_said = now;
            r.say("{{\"type\":\"phase\",\"phase\":\"preparing\",\"message\":\"Working out where the adapter begins\",\"done\":{d},\"total\":{d}}}", .{ done, total });
        }
        return r.look() != .go_on;
    }
    /// The model asks this between layers.
    fn enough(raw: *anyopaque) bool {
        const r: *Run = @ptrCast(@alignCast(raw));
        return switch (r.look()) {
            .go_on => false,
            .stop => true,
            .stop_and_save => r.studio.now(r.studio.context) -| r.wish_at > patience_ms,
        };
    }
    fn bye(r: *Run) void {
        r.say("{{\"type\":\"done\",\"stopped\":true}}", .{});
    }

    // ── Getting ready ───────────────────────────────────────────────────

    fn path(r: *const Run, b: *[4096]u8, name: []const u8) Error![]const u8 {
        return files.join(b, r.folder, name);
    }
    fn refuse(r: *Run, why: []const u8) Error {
        r.why = why;
        return error.Refused;
    }
    fn settings(r: *Run) Error!void {
        var b: [4096]u8 = undefined;
        r.config = try files.Map.open(try r.path(&b, "config.json"));
        const all = Json.parse(r.config.bytes);
        if (!all.get("format").is("sbai-training") or all.get("version").int() != 1) return r.refuse("The configuration of this run cannot be read");
        const m = all.get("model");
        if (!m.get("local").yes(false)) return r.refuse("Download this model first, then choose it from this computer");
        const s = &r.s;
        s.folder = m.get("id").text(try r.memory.take(u8, m.get("id").raw.len)) catch return r.refuse("The model's folder has no readable name");
        if (m.get("adapter").yes(false)) try r.goOn(m) else if (m.get("gguf").yes(false) and !load.Weights.isGguf(s.folder)) return r.refuse("Choose the model's .gguf file itself");
        s.form = std.meta.stringToEnum(rows.Form, all.get("dataset").get("form").word()) orelse return r.refuse("Rows of this form cannot be trained yet");
        const t = all.get("training");
        const method = std.meta.stringToEnum(enum { qlora, lora, full, pretrain, preference }, t.get("method").word()) orelse return r.refuse("This method cannot be done yet");
        if (method == .pretrain and s.form != .text) return r.refuse("Continued pretraining needs rows with text");
        if ((method == .preference) != (s.form == .preference)) return r.refuse(if (method == .preference) "Preferences need rows with a good and a bad answer" else "Rows with a good and a bad answer are for the method Preferences");
        if (method == .full and r.s.adapter.len > 0) return r.refuse("An adapter cannot be trained in full. Choose LoRA or QLoRA");
        if (method == .preference) {
            var way: prefer.Way = .{ .beta = number(t, "beta", 0.1), .good = number(t, "kto_good", 1), .bad = number(t, "kto_bad", 1) };
            if (!(way.beta > 0)) return r.refuse("Beta must be above 0");
            inline for (.{ .{ "preference_method", "method" }, .{ "dpo_loss", "dpo" }, .{ "kto_loss", "kto" } }) |x| {
                const v = t.get(x[0]);
                if (v.there()) @field(way, x[1]) = std.meta.stringToEnum(@FieldType(prefer.Way, x[1]), v.word()) orelse return r.refuse("This way of learning from preferences is not known");
            }
            s.prefer = way;
            const system = t.get("system_prompt");
            if (system.there()) s.system = system.text(try r.memory.take(u8, system.raw.len + 1)) catch return r.refuse("The system prompt cannot be read");
        }
        if (t.get("limit").is("epochs")) s.epochs = t.get("epochs").float() orelse 3;
        s.steps = whole(t, "max_steps", 60);
        s.context = @intCast(@max(16, whole(t, "context", 2048)));
        s.rate = number(t, "learning_rate", 2e-4);
        s.table_rate = number(t, "embedding_learning_rate", 0);
        s.kind = if (t.get("optimizer").is("adamw")) .full else if (!t.get("optimizer").there() or t.get("optimizer").is("adamw_8bit")) .eight else return r.refuse("This optimizer cannot be used yet");
        if (t.get("schedule").there()) s.schedule = std.meta.stringToEnum(optimizer.Schedule, t.get("schedule").word()) orelse return r.refuse("This schedule cannot be used yet");
        s.lines = @max(1, whole(t, "batch_size", 4)) * @max(1, whole(t, "accumulation", 8));
        s.warmup = whole(t, "warmup_steps", 5);
        s.decay = number(t, "weight_decay", 0.001);
        s.beta1 = number(t, "beta1", 0.9);
        s.beta2 = number(t, "beta2", 0.999);
        s.max_gradient = number(t, "max_gradient", 1);
        s.seed = whole(t, "seed", 3407);
        s.recompute = std.meta.stringToEnum(model.Recompute, t.get("recompute").word()) orelse .on;
        if (t.get("devices").there() and !t.get("devices").is("auto") and !t.get("devices").is("one")) return r.refuse("A run uses one graphics card");
        s.packing = t.get("packing").yes(true);
        s.answers_only = t.get("answers_only").yes(true);
        s.smoothing = number(t, "label_smoothing", 0);
        s.noise = number(t, "embedding_noise", 0);
        s.save_every = whole(t, "save_every", 0);
        s.keep = @intCast(whole(t, "keep_checkpoints", 2));
        s.evaluate_every = number(t, "evaluate_every", 0);
        s.patience = whole(t, "patience", 0);
        s.budget = @intFromFloat(std.math.clamp(number(t, "memory_budget", 0), 0, 1024) * (1 << 30));
        if (t.get("offload").there()) s.offload = std.meta.stringToEnum(@TypeOf(s.offload), t.get("offload").word()) orelse return r.refuse("This way to keep layers in RAM is not known");
        s.offload_layers = whole(t, "offload_layers", 8);
        s.prefetch = @min(8, whole(t, "prefetch", 2));
        s.log_every = @max(1, whole(all.get("logging"), "log_every", 1));
        s.event_files = all.get("logging").get("event_files").yes(false);
        s.want = .{ .adapter = null, .seed = s.seed };
        if (method == .full) return;
        const l = all.get("lora");
        s.dropout = number(l, "lora_dropout", 0);
        s.plus = number(l, "lora_plus", 0);
        s.want.four_bits = method == .qlora or method == .preference;
        if (s.adapter.len > 0) {
            const e = &r.earlier;
            s.want.adapter = e.adapter;
            s.want.earlier = e;
            r.log("info", "It goes on with the adapter as it is: rank {d}, alpha {d}, its own layers{s}. The settings for new adapters are not used, except dropout and LoRA+", .{ e.adapter.rank, e.adapter.alpha, if (e.adapter.kind == .dora) ", DoRA" else "" });
            return;
        }
        const kind = l.get("lora_kind");
        var a: load.Adapter = .{ .rank = @intCast(whole(l, "lora_rank", 16)), .alpha = number(l, "lora_alpha", 32), .root = kind.is("rslora") };
        if (l.get("lora_modules").isArray()) {
            a.modules = .empty;
            var it = l.get("lora_modules").items();
            while (it.next()) |x| {
                if (x.is("all-linear")) a.modules = .full else if (x.is("embed_tokens")) a.table = true else if (x.is("lm_head")) a.out = true else a.modules.insert(std.meta.stringToEnum(model.Module, x.word()) orelse return r.refuse("One of the chosen layers is not in this model"));
            }
        }
        if (kind.there() and !kind.is("rslora")) a.kind = std.meta.stringToEnum(@TypeOf(a.kind), kind.word()) orelse return r.refuse("This kind of adapter cannot be trained yet");
        if (a.kind == .loftq and !s.want.four_bits) return r.refuse("LoftQ makes up for the rounding to 4 bits: choose QLoRA, or another kind of adapter");
        s.want.adapter = a;
    }
    /// The run begins with the adapter in `s.folder`.
    fn goOn(r: *Run, m: Json) Error!void {
        const s = &r.s;
        s.adapter = s.folder;
        r.earlier.open(&r.memory, s.adapter, &r.why) catch |e| return e;
        // The studio may know better where the base model is now.
        const given = m.get("base");
        s.folder = if (given.isString() and given.raw.len > 2) given.text(try r.memory.take(u8, given.raw.len)) catch return r.refuse("The base model's folder has no readable name") else r.earlier.base;
        var b: [4096]u8 = undefined;
        if (load.Weights.isGguf(s.folder) and files.exists(s.folder) or files.exists(try files.join(&b, s.folder, "config.json"))) return;
        r.why = std.fmt.bufPrint(&r.said, "The adapter belongs to the model {s}, which is not on this computer at that place", .{s.folder[0..@min(500, s.folder.len)]}) catch "The adapter's base model is not on this computer";
        return error.Refused;
    }
    fn whole(v: Json, name: []const u8, usual: u64) u64 {
        const x = v.get(name).int() orelse return usual;
        return if (x < 0) usual else @intCast(x);
    }
    fn number(v: Json, name: []const u8, usual: f64) f64 {
        return v.get(name).float() orelse usual;
    }

    fn data(r: *Run) Error!void {
        var b: [4096]u8 = undefined;
        // These stay open: the words lie in them.
        if (r.loaded.weights.header) |*h| r.words.openGguf(&r.memory, r.loaded.weights.maps[0].bytes, h) catch |e| {
            r.why = r.words.trouble;
            return e;
        } else {
            const main = try files.Map.open(try files.join(&b, r.s.folder, "tokenizer.json"));
            const config = files.Map.open(try files.join(&b, r.s.folder, "tokenizer_config.json")) catch files.Map{};
            const template = files.Map.open(try files.join(&b, r.s.folder, "chat_template.jinja")) catch files.Map{};
            r.words.open(&r.memory, main.bytes, config.bytes, template.bytes) catch |e| {
                r.why = r.words.trouble;
                return e;
            };
        }
        if (r.s.form != .text and r.words.template.len > 0) r.template.read(r.words.template) catch |e| {
            r.why = r.template.problem();
            return e;
        };
        const how: rows.How = .{ .form = r.s.form, .context = r.s.context, .answers_only = r.s.answers_only, .system = r.s.system, .alone = if (r.s.prefer) |p| p.method == .kto else false };
        var text = try files.Map.open(try r.path(&b, "rows.jsonl"));
        defer text.close();
        var held: files.Map = .{};
        const held_path = try r.path(&b, "rows-evaluation.jsonl");
        if (files.exists(held_path)) held = try files.Map.open(held_path);
        defer held.close();
        var hash: Sha256 = .init();
        // The name may change, and what only says how to go on.
        hash.update(r.config.bytes);
        hash.update(text.bytes);
        hash.update(held.bytes);
        const digest = hash.final();
        r.head.fingerprint = std.mem.readInt(u64, digest[0..8], .little);
        r.learn.read(&r.memory, &r.words, &r.template, text.bytes, how) catch |e| {
            r.why = r.learn.why;
            return e;
        };
        if (held.bytes.len > 0 and r.s.evaluate_every > 0) r.held.read(&r.memory, &r.words, &r.template, held.bytes, how) catch |e| switch (e) {
            error.NoRows => r.log("warning", "None of the rows held out can be used: there is no evaluation", .{}),
            else => return e,
        };
        const token_count: usize = r.words.sizes.len;
        if (token_count > r.loaded.config.shape.vocab) {
            for ([_]*const rows.Rows{ &r.learn, &r.held }) |x| for (x.list) |row| for (row) |t| if (t & 0x7fffffff >= r.loaded.config.shape.vocab) return r.refuse("The tokenizer has words that the model does not know");
        }
        r.log("info", "{d} rows, {d} tokens; {d} rows cut to {d} tokens, {d} left out", .{ r.learn.list.len, r.learn.total, r.learn.cut, r.s.context, r.learn.skipped });
        if (r.learn.skipped > 0 and r.learn.why.len > 0) r.log("warning", "The model's chat template refused a row: {s}", .{r.learn.why});
    }

    // ── The training ────────────────────────────────────────────────────

    fn train(r: *Run, from: ?u64) Error!void {
        const s = &r.s;
        const m = &r.loaded.model;
        const params = m.params;
        const longest = @max(r.learn.longest, r.held.longest);
        if (s.prefer) |way| {
            const a = &s.want.adapter.?;
            // With these the model without its adapter is not the one at the start.
            if (s.want.earlier != null or a.kind == .pissa or a.kind == .loftq) r.reference = .start;
            if (!way.looksBack()) r.reference = .none;
        }
        const joined: usize = if (s.packing) @intCast(@max(longest, @min(s.context, r.learn.total))) else 0;
        const most = @max(longest, joined);
        r.most = most;
        m.stop = .{ .context = r, .ask = enough };
        const why = r.toCard(most) catch |e| return if (e == error.Stopped) r.bye() else if (e == error.Refused) error.Refused else r.blame(@errorCast(e));
        if (!r.on_card) {
            r.loaded.here() catch |e| {
                r.why = r.loaded.why;
                return e;
            };
            try m.prepare(&r.memory, most, s.recompute, true, s.dropout > 0);
        }
        r.states = try r.memory.take(optimizer.State, params.len);
        var numbers: usize = 0;
        for (r.states, params) |*x, *p| {
            x.* = try .init(s.kind, &r.memory, p.w.len);
            numbers += p.w.len;
        }
        r.header = try r.memory.take(u8, 4096 + params.len * 300);
        const room = try rows.Room.init(&r.memory, most);
        if (s.prefer) |way| {
            r.judge = try .init(&r.memory, way, rows.most_joined, most);
            if (way.measures()) r.other_room = try .init(&r.memory, most);
        }
        var limit: u64 = std.math.maxInt(u64);
        if (s.epochs) |e| limit = @max(1, @as(u64, @intFromFloat(@ceil(e * @as(f64, @floatFromInt(r.learn.list.len)) - 1e-6))));
        var stream = try rows.Stream.init(&r.memory, &r.learn, s.seed, joined, limit);
        const total = if (s.epochs != null) (stream.count() + s.lines - 1) / s.lines else s.steps;
        var held: ?rows.Stream = if (r.held.list.len > 0) try rows.Stream.init(&r.memory, &r.held, null, joined, r.held.list.len) else null;
        const evaluate: u64 = if (held != null) @max(1, @as(u64, @intFromFloat(@round(s.evaluate_every * @as(f64, @floatFromInt(total)))))) else 0;
        if (s.patience > 0 and held != null) {
            r.best = try r.memory.take([]F, params.len);
            for (r.best, params) |*x, *p| {
                x.* = try r.memory.take(F, p.w.len);
                @memcpy(x.*, p.w);
            }
        }
        try r.gather();
        if (r.reference == .start) {
            if (r.on_card) {
                r.engine.push(r.states) catch |e| return r.blame(e);
                r.engine.renew() catch |e| return r.blame(e);
                r.engine.keepStart() catch |e| return r.blame(e);
            } else {
                m.renew();
                try m.keepStart(&r.memory);
            }
        }
        if (from) |step| {
            var b: [4096]u8 = undefined;
            var name: [40]u8 = undefined;
            r.head = try checkpoint.load(try r.path(&b, std.fmt.bufPrint(&name, "checkpoints/{d}", .{step}) catch unreachable), r.head.fingerprint, r.pieces);
            if (r.head.step != step) return error.Damaged;
            for (0..r.head.step * s.lines) |_| _ = stream.next(null);
        }
        if (r.on_card) {
            r.engine.push(r.states) catch |e| return r.blame(e);
            r.engine.renew() catch |e| return r.blame(e);
            r.log("info", "{d} numbers learn, on the {s}, with {d} MB of its memory and {d} MB of RAM", .{ numbers, r.card.name, r.engine.d.used >> 20, r.memory.used >> 20 });
        } else r.log("info", "{d} numbers learn, on the processor ({s}), with {d} MB of memory", .{ numbers, why, r.memory.used >> 20 });
        r.say("{{\"type\":\"begin\",\"step\":{d},\"total\":{d}}}", .{ r.head.step, total });
        if (!r.on_card) m.renew();
        if (s.event_files) {
            var b: [4096]u8 = undefined;
            const at = try r.path(&b, "events");
            if (!files.exists(at) and !files.makeFolder(at)) return error.FolderProblem;
            try r.events.open(at, r.head.step);
        }
        r.phase("training", "");

        var watch: Watch = .{};
        var saved: ?u64 = from;
        while (r.head.step < total) {
            const began = r.studio.now(r.studio.context);
            const step = r.head.step + 1;
            if (r.on_card) r.engine.forget() catch |e| return r.blame(e) else for (params) |*p| @memset(p.g, 0);
            var loss: f64 = 0;
            var learned: u64 = 0;
            var tokens: u64 = 0;
            const before = stream.given;
            if (s.prefer != null) r.judge.totals = .{};
            if (s.prefer) |way| if (way.measures()) {
                r.judge.moved = r.movement(&stream, &room, s.lines) catch |e| {
                    if (e != error.Stopped) return r.blame(e);
                    stream.given = before;
                    return if (r.wish == .stop) r.bye() else r.finish(saved);
                };
                stream.given = before;
            };
            for (0..s.lines) |i| {
                if (r.look() == .stop) return r.bye();
                const line = stream.next(&room) orelse break;
                // Divided at the end, when it is known how many words count.
                var how: model.Learn = .{ .scale = 1, .smoothing = s.smoothing, .dropout = s.dropout, .noise = s.noise, .key = random.keyOf(s.seed, &.{ 0x11e, step, i }) };
                loss += (if (s.prefer != null) r.compare(&line, &room, &how) else if (r.on_card) r.engine.train(&line, &how) else m.train(&line, &how)) catch |e| {
                    if (e != error.Stopped) return r.blame(e);
                    if (r.wish == .stop) return r.bye();
                    // What is saved is the last whole step.
                    stream.given = before;
                    return r.finish(saved);
                };
                for (line.targets) |t| learned += @intFromBool(t >= 0);
                tokens += line.tokens.len;
            }
            if (s.prefer != null) {
                loss = r.judge.totals.loss;
                learned = r.judge.totals.count;
            }
            const one = 1 / @as(f64, @floatFromInt(@max(1, learned)));
            loss *= one;
            var square: f64 = 0;
            if (r.on_card) square = r.engine.square() catch |e| return r.blame(e) else for (params) |*p| {
                square += optimizer.square(r.pool, p.g);
            }
            const length = @sqrt(square) * one;
            switch (watch.look(loss, length)) {
                .fine => {
                    const cut = if (s.max_gradient > 0 and length > s.max_gradient) s.max_gradient / length else 1;
                    for (params, r.states, 0..) |*p, *x, i| {
                        const rate = switch (p.group) {
                            .usual => s.rate,
                            .second_factor => if (s.plus > 0) s.rate * s.plus else s.rate,
                            .table => if (s.table_rate > 0) s.table_rate else if (s.want.adapter == null) s.rate else s.rate / 10,
                        };
                        const how: optimizer.How = .{ .step = step, .rate = rate * optimizer.rate(s.schedule, step, total, s.warmup), .decay = if (p.decay) s.decay else 0, .beta1 = s.beta1, .beta2 = s.beta2, .scale = one * cut, .seed = s.seed };
                        if (r.on_card) r.engine.update(i, &how) catch |e| return r.blame(e) else x.update(r.pool, p.w, p.g, &how, i);
                    }
                    if (r.on_card) r.engine.renew() catch |e| return r.blame(e) else m.renew();
                },
                .skip => r.log("warning", "Step {d} gave numbers that are none: the weights stay as they were", .{step}),
                .stop => return if (std.math.isFinite(loss) and std.math.isFinite(length)) error.CameApart else error.NoNumber,
            }
            r.head.step = step;
            r.head.tokens += tokens;
            r.last_loss = loss;
            const speaks = step % s.log_every == 0 or step == total;
            if (speaks) r.say("{{\"type\":\"step\",\"step\":{d},\"epoch\":{d:.4},\"loss\":{f},\"learning_rate\":{f},\"gradient\":{f},\"tokens\":{d},\"ms\":{d}}}", .{
                step,                                                                      @as(f64, @floatFromInt(stream.given)) / @as(f64, @floatFromInt(r.learn.list.len)), Number{ .x = loss },
                Number{ .x = s.rate * optimizer.rate(s.schedule, step, total, s.warmup) }, Number{ .x = length },                                                             r.head.tokens,
                r.studio.now(r.studio.context) -| began,
            });
            if (speaks) {
                try r.events.add("loss", step, loss);
                try r.events.add("learning_rate", step, s.rate * optimizer.rate(s.schedule, step, total, s.warmup));
                try r.events.add("gradient", step, length);
                if (s.prefer != null) try r.metrics(step);
            }
            if (r.look() != .go_on) break;
            if (evaluate > 0 and (step % evaluate == 0 or step == total)) {
                r.phase("evaluating", "");
                const now = r.evaluation(&held.?, &room) catch |e| {
                    if (e != error.Stopped) return r.blame(e);
                    if (r.wish == .stop) return r.bye();
                    break;
                };
                r.say("{{\"type\":\"evaluation\",\"step\":{d},\"loss\":{f}}}", .{ step, Number{ .x = now } });
                try r.events.add("evaluation_loss", step, now);
                if (now < r.head.best) {
                    r.head.best = now;
                    r.head.since_best = 0;
                    if (r.on_card and r.best.len > 0) r.engine.pullWeights() catch |e| return r.blame(e);
                    for (r.best, params) |x, *p| @memcpy(x, p.w);
                } else r.head.since_best += 1;
                if (s.patience > 0 and r.head.since_best >= s.patience) {
                    r.log("info", "No better for {d} evaluations: the run ends early", .{r.head.since_best});
                    break;
                }
                r.phase("training", "");
            }
            if (s.save_every > 0 and step % s.save_every == 0) {
                try r.save();
                saved = step;
                r.phase("training", "");
            }
        }
        if (r.wish == .stop) return r.bye();
        return r.finish(saved);
    }
    /// The run goes to the card when there is one that holds it. Otherwise
    /// the text says why not.
    fn toCard(r: *Run, most: usize) (card_model.Error || error{Refused})![]const u8 {
        const s = &r.s;
        const m = &r.loaded.model;
        if (r.where == .processor) return "as it was told to";
        if (card_model.refusal(&m.shape)) |why| return r.stay("{s}", .{why});
        r.card.open() catch |e| return r.stay("{s}", .{switch (e) {
            error.NoDriver, error.NoCard => "there is no NVIDIA card with its driver",
            error.TooOld => "the NVIDIA card is older than the RTX 30 series",
            else => r.card.trouble(),
        }});
        const plan: card_model.Plan = .{ .most = most, .ahead = if (s.prefetch == 0) 4 else @intCast(s.prefetch), .dropout = s.dropout > 0, .states = s.kind, .keep_start = r.reference == .start };
        try r.engine.init(&r.memory, m, plan);
        var room = (r.card.free() catch 0) -| card_reserve;
        if (s.budget > 0) room = @min(room, s.budget);
        const e = &r.engine;
        const whole_run = e.d.used;
        if (s.recompute == .ram and e.d.used > room) try e.putInputsAway();
        if (s.offload == .count) try e.putAway(@intCast(@min(s.offload_layers, m.shape.layers)));
        if (e.d.used > room and (s.offload != .auto or !try e.fit(room))) {
            const need = e.d.used;
            r.card.close();
            return r.stay("the run needs {d} MB of graphics memory and {d} MB can be had; {s}a shorter context, a lower rank or QLoRA need less", .{ need >> 20, room >> 20, if (s.offload == .auto) "" else "more layers in RAM, " });
        }
        // Recomputing makes the run fit; what is free is still used, as it is
        // faster and gives the same numbers.
        const spare = if (s.recompute == .off) room else room -| card_spare;
        try e.keepMore(spare);
        if (s.recompute == .ram and e.work.len < m.shape.layers and !e.plan.inputs_away) {
            try e.putInputsAway();
            try e.keepMore(spare);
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
            if (e.plan.away > 0) r.log("info", "{d} of {d} layers wait in RAM ({d} MB): all of them would need {d} MB of graphics memory, and {d} MB can be had", .{ e.plan.away, m.shape.layers, bytes >> 20, whole_run >> 20, room >> 20 });
            if (e.plan.inputs_away) r.log("info", "The inputs of the layers wait in RAM for the way back", .{});
        }
        const device = r.card.load(e.d.used) catch {
            const why = r.stay("{s}", .{r.card.trouble()});
            r.card.close();
            return why;
        };
        try e.fill(device, ram);
        r.on_card = true;
        const kept = r.engine.work.len;
        if (kept < m.shape.layers) r.log("info", "The work of {d} of {d} layers is stored, that of the others is done twice", .{ kept, m.shape.layers });
        r.gauge = card.Gauge.open(&r.card);
        return "";
    }
    fn stay(r: *Run, comptime f: []const u8, args: anytype) error{Refused}![]const u8 {
        const why = std.fmt.bufPrint(&r.reason, f, args) catch "the card cannot be used";
        if (r.where != .card) return why;
        r.why = std.fmt.bufPrint(&r.said, "The run was told to use the graphics card, and it cannot: {s}", .{why}) catch why;
        return error.Refused;
    }
    /// The card stopped working: says what it said.
    fn blame(r: *Run, e: card_model.Error) Error {
        if (e == error.NotANumber) {
            r.why = load.Loaded.not_numbers;
            return error.WeightsBroken;
        }
        if (e == error.NotEnoughMemory) return error.NotEnoughMemory;
        if (e == error.Stopped) return error.Stopped;
        if (r.why.len == 0) r.why = r.card.trouble();
        return if (e == error.CardFull) error.CardFull else error.CardFailed;
    }
    fn evaluation(r: *Run, held: *rows.Stream, room: *const rows.Room) card_model.Error!f64 {
        held.given = 0;
        var loss: f64 = 0;
        var learned: u64 = 0;
        r.good_of = r.held.good;
        const way = r.s.prefer orelse {
            while (held.next(room)) |line| {
                loss += try if (r.on_card) r.engine.loss(&line) else r.loaded.model.loss(&line);
                for (line.targets) |t| learned += @intFromBool(t >= 0);
            }
            return loss / @as(f64, @floatFromInt(@max(1, learned)));
        };
        const j = &r.judge;
        j.totals = .{};
        if (way.measures()) {
            j.moved = try r.movement(held, room, std.math.maxInt(u64));
            held.given = 0;
        }
        while (held.next(room)) |line| {
            try r.lookBack(&line, room);
            const n = try r.wordLosses(&line, .own);
            prefer.Judge.weigh(j, &line, j.losses[0..n], j.losses[0..n]);
        }
        return j.totals.loss / @as(f64, @floatFromInt(@max(1, j.totals.count)));
    }

    // ── Preferences ─────────────────────────────────────────────────────

    /// The losses of the line's words go to the judge's `losses`.
    fn wordLosses(r: *Run, line: *const model.Line, with: model.With) card_model.Error!usize {
        var n: usize = 0;
        for (line.targets) |t| n += @intFromBool(t >= 0);
        const to = r.judge.losses[0..n];
        if (r.on_card) {
            r.engine.with = with;
            defer r.engine.with = .own;
            _ = try r.engine.loss(line);
            for (to, r.engine.words[0..n]) |*o, x| o.* = x;
        } else {
            const m = &r.loaded.model;
            m.with = with;
            defer m.with = .own;
            _ = try m.loss(line);
            @memcpy(to, m.row_loss[0..n]);
        }
        return n;
    }
    /// What the model said at the start.
    fn lookBack(r: *Run, line: *const model.Line, room: *const rows.Room) card_model.Error!void {
        const j = &r.judge;
        if (j.way.method == .kto) for (j.good[0..line.segments.len], room.rows[0..line.segments.len]) |*g, row| {
            g.* = r.good_of[row];
        };
        if (!j.way.looksBack()) return;
        const n = try r.wordLosses(line, r.reference);
        prefer.Judge.sums(line, j.losses[0..n], j.before, null);
    }
    fn compare(r: *Run, line: *const model.Line, room: *const rows.Room, how: *model.Learn) card_model.Error!f64 {
        r.good_of = r.learn.good;
        try r.lookBack(line, room);
        how.judge = r.judge.learns();
        how.smoothing = 0;
        return if (r.on_card) r.engine.train(line, how) else r.loaded.model.train(line, how);
    }
    /// How much likelier than at the start the model finds answers that
    /// belong to other prompts, over so many lines.
    fn movement(r: *Run, stream: *rows.Stream, room: *const rows.Room, lines: u64) card_model.Error!f64 {
        const j = &r.judge;
        var total: f64 = 0;
        var count: usize = 0;
        var i: u64 = 0;
        while (i < lines) : (i += 1) {
            const line = stream.next(room) orelse break;
            var at: usize = 0;
            while (stream.others(room.rows[0..line.segments.len], &at, &r.other_room, r.most)) |other| {
                const k = other.segments.len;
                for ([_]model.With{ r.reference, .own }, [_]f64{ 1, -1 }) |with, sign| {
                    const n = try r.wordLosses(&other, with);
                    prefer.Judge.sums(&other, j.losses[0..n], j.now, null);
                    for (j.now[0..k]) |x| total += sign * x;
                }
                count += k;
            }
        }
        return @max(0, total / @as(f64, @floatFromInt(@max(1, count))));
    }
    fn metrics(r: *Run, step: u64) Error!void {
        const j = &r.judge;
        const t = &j.totals;
        const of = struct {
            fn f(x: f64, n: u64) f64 {
                return if (n == 0) std.math.nan(f64) else x / @as(f64, @floatFromInt(n));
            }
        }.f;
        const pairs = j.way.method != .kto;
        for ([_]struct { []const u8, f64 }{
            .{ "Reward of good answers", of(t.reward_good, t.good) },
            .{ "Reward of bad answers", of(t.reward_bad, t.bad) },
            .{ if (pairs) "Good answer preferred" else "Moved on other answers", if (pairs) of(@floatFromInt(t.right), t.count) else j.moved },
        }) |x| {
            if (!std.math.isFinite(x[1]) or !pairs and j.way.kto != .kto and x[0][0] == 'M') continue;
            r.say("{{\"type\":\"metric\",\"name\":\"{s}\",\"step\":{d},\"value\":{f}}}", .{ x[0], step, Number{ .x = x[1] } });
            try r.events.add(x[0], step, x[1]);
        }
    }

    // ── To the disk ─────────────────────────────────────────────────────

    /// Everything a checkpoint holds, in its order.
    fn gather(r: *Run) Error!void {
        const params = r.loaded.model.params;
        const all = try r.memory.take([]u8, params.len * 8);
        var n: usize = 0;
        for (params, r.states) |*p, *x| {
            for ([_][]u8{ std.mem.sliceAsBytes(p.w), std.mem.sliceAsBytes(x.m), std.mem.sliceAsBytes(x.v), std.mem.sliceAsBytes(x.m8), x.v8, std.mem.sliceAsBytes(x.m_scale), std.mem.sliceAsBytes(x.v_scale) }) |piece| {
                all[n] = piece;
                n += 1;
            }
        }
        for (r.best) |x| {
            all[n] = std.mem.sliceAsBytes(x);
            n += 1;
        }
        r.pieces = all[0..n];
    }
    fn save(r: *Run) Error!void {
        r.phase("saving", "Writing a checkpoint");
        if (r.on_card) r.engine.pull(r.states) catch |e| return r.blame(e);
        var b: [4096]u8 = undefined;
        const all = try r.path(&b, "checkpoints");
        if (!files.exists(all) and !files.makeFolder(all)) return error.FolderProblem;
        var need: u64 = 1 << 20;
        for (r.pieces) |p| need += p.len;
        var name: [40]u8 = undefined;
        var c: [4096]u8 = undefined;
        const real = try r.path(&c, std.fmt.bufPrint(&name, "checkpoints/{d}", .{r.head.step}) catch unreachable);
        var f: files.Folder = .{};
        try f.begin(real, need);
        errdefer f.drop();
        const parts = try r.constPieces();
        try checkpoint.save(&f, r.head, parts);
        try f.finish();
        r.say("{{\"type\":\"checkpoint\",\"step\":{d},\"path\":\"checkpoints/{d}\",\"loss\":{f},\"bytes\":{d}}}", .{ r.head.step, r.head.step, Number{ .x = r.last_loss }, f.bytes });
        if (r.s.keep == 0) return;
        var list: [1024]u64 = undefined;
        const steps = files.steps(all, &list);
        if (steps.len > r.s.keep) for (steps[0 .. steps.len - r.s.keep]) |old| {
            if (old == r.head.step) continue;
            files.removeFolder(try r.path(&c, std.fmt.bufPrint(&name, "checkpoints/{d}", .{old}) catch unreachable)) catch {
                r.log("warning", "The checkpoint of step {d} could not be deleted", .{old});
                continue;
            };
            r.say("{{\"type\":\"checkpoint_removed\",\"step\":{d}}}", .{old});
        };
    }
    fn constPieces(r: *Run) Error![]const []const u8 {
        // []u8 and []const u8 lie in memory alike.
        return @as([*]const []const u8, @ptrCast(r.pieces.ptr))[0..r.pieces.len];
    }
    fn finish(r: *Run, saved: ?u64) Error!void {
        if (r.head.step == 0) return r.bye();
        if (saved != r.head.step) try r.save();
        if (r.best.len > 0 and r.head.best < std.math.inf(f64)) for (r.best, r.loaded.model.params) |x, *p| @memcpy(p.w, x);
        r.phase("saving", "Writing the result");
        try r.result();
        r.say("{{\"type\":\"done\",\"stopped\":{},\"result\":\"result\"}}", .{r.wish != .go_on});
    }
    fn result(r: *Run) Error!void {
        const params = r.loaded.model.params;
        const list = try r.memory.take(files.Tensor, params.len);
        const adapter = r.s.want.adapter;
        var need: u64 = 32 << 20;
        for (list, params) |*t, *p| {
            const flat = p.rows == 1 and !std.mem.endsWith(u8, p.name, "lora_A.weight") and !std.mem.endsWith(u8, p.name, "lora_B.weight");
            t.* = .{ .name = p.name, .kind = if (adapter == null) .BF16 else .F32, .shape = if (flat) .{ p.cols, 0 } else .{ p.rows, p.cols }, .numbers = p.w };
            if (t.shape[1] == 0) t.dims = 1;
            need += t.size();
        }
        // Beside what was learned stands the start, to be taken away from the
        // model as it is.
        for (r.loaded.model.layers) |*l| for (&l.linear) |*x| if (x.start) |low| {
            const a = &list[x.a];
            const o = &list[x.b];
            a.beside = low.a;
            a.line = a.numbers.len;
            a.shape[0] *= 2;
            o.beside = low.b;
            o.line = o.shape[1];
            o.shape[1] *= 2;
            need += a.size() + o.size();
        };
        var b: [4096]u8 = undefined;
        var f: files.Folder = .{};
        try f.begin(try r.path(&b, "result"), need);
        errdefer f.drop();
        try files.writeTensors(&f, if (adapter == null) "model.safetensors" else "adapter_model.safetensors", list, r.header);
        for ([_][]const u8{ "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "chat_template.jinja", "generation_config.json", "config.json" }) |name| {
            if (adapter != null and std.mem.endsWith(u8, name, "config.json") and name[0] != 't') continue;
            var p: [4096]u8 = undefined;
            var map = files.Map.open(try files.join(&p, r.s.folder, name)) catch continue;
            defer map.close();
            try f.file(name, map.bytes);
        }
        if (adapter) |a| {
            var w: std.Io.Writer = .fixed(&r.text);
            r.adapterConfig(&w, &a) catch return error.PathTooLong;
            try f.file("adapter_config.json", w.buffered());
        }
        try f.finish();
    }
    fn adapterConfig(r: *Run, w: *std.Io.Writer, a: *const load.Adapter) std.Io.Writer.Error!void {
        // The start takes as many ranks again; the strength stays.
        const twice: usize = if ((a.kind == .pissa or a.kind == .loftq)) 2 else 1;
        try w.print("{{\"peft_type\":\"LORA\",\"task_type\":\"CAUSAL_LM\",\"base_model_name_or_path\":\"{f}\",\"r\":{d},\"lora_alpha\":{d},\"lora_dropout\":{d},\"use_rslora\":{},\"use_dora\":{},\"bias\":\"none\",\"fan_in_fan_out\":false,\"inference_mode\":true,\"target_modules\":[", .{ Escaped{ .text = r.s.folder }, a.rank * twice, a.alpha * @as(f64, @floatFromInt(twice)), r.s.dropout, a.root, a.kind == .dora });
        var modules = a.modules;
        var it = modules.iterator();
        var first = true;
        while (it.next()) |m| {
            try w.print("{s}\"{t}\"", .{ if (first) "" else ",", m });
            first = false;
        }
        const tied = r.loaded.config.shape.tied;
        const table = a.table or tied and a.out;
        const out = a.out and !tied;
        try w.print("],\"modules_to_save\":{s}}}", .{if (table and out) "[\"embed_tokens\",\"lm_head\"]" else if (table) "[\"embed_tokens\"]" else if (out) "[\"lm_head\"]" else "null"});
    }
};

/// A text inside the quotes of JSON.
pub const Escaped = struct {
    text: []const u8,
    pub fn format(e: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (e.text) |c| switch (c) {
            '"', '\\' => try w.print("\\{c}", .{c}),
            0...31 => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        };
    }
};
/// A member that is left out when it is not known.
const Member = struct {
    name: []const u8,
    x: ?u64,
    real: ?f64 = null,
    pub fn format(m: Member, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (m.x) |x| try w.print(",\"{s}\":{d}", .{ m.name, x });
        if (m.real) |x| try w.print(",\"{s}\":{d:.1}", .{ m.name, x });
    }
};
/// A number, or null when it is none.
pub const Number = struct {
    x: f64,
    pub fn format(n: Number, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.math.isFinite(n.x)) try w.print("{e:.6}", .{n.x}) else try w.writeAll("null");
    }
};
/// What to tell people.
pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.NotEnoughMemory => "There is not enough memory for this run. Choose a shorter context, a lower rank, QLoRA, or a smaller model.",
        error.NotEnoughSpace => "The disk has too little space for the checkpoint or the result.",
        error.ModelUnsupported => "This model cannot be trained yet",
        error.ConfigBroken, error.WeightsBroken => "The model's files are damaged or not complete",
        error.WeightMissing, error.WeightShape => "The model's files do not fit together",
        error.TooManyWeights => "The model has more parts than this program can hold",
        error.NothingToTrain => "Choose at least one layer to train.",
        error.TokenizerBroken, error.TokenizerUnsupported => "The model's tokenizer cannot be used",
        error.TemplateBroken, error.TemplateUnsupported, error.TemplateTooLong, error.TemplateRefused => "The model's chat template cannot be used",
        error.NoTemplate => "This model has no chat template. Choose a chat model, or rows with plain text.",
        error.NoRows => "None of the rows holds anything to learn. Check which columns are used, and that there are answers.",
        error.NotACheckpoint, error.Damaged => "The checkpoint is damaged. Go on from an older one.",
        error.OtherRun => "The checkpoint belongs to other settings or other rows.",
        error.CameApart => "The loss rose far above where it was: the run came apart. Try a lower learning rate.",
        error.NoNumber => "Several steps in a row gave numbers that are none. Try a lower learning rate.",
        error.FileMissing => "A file of the model or the run is missing.",
        error.Refused => "This run cannot be done",
        error.CardFull => "The graphics card has too little free memory. Close other programs that use it, or choose a shorter context or QLoRA.",
        error.CardFailed => "The graphics card could not go on. Go on from the last checkpoint, or restart the computer first",
        else => "A file could not be read or written",
    };
}
