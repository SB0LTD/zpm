//! One run from its folder to its result, after sbai's TRAINING.md: reads the
//! configuration and the rows, trains, tells what happens line by line, and
//! can go on from a checkpoint as if there had been no break.
const std = @import("std");
const Pool = @import("task_pool").Pool;
const Sha256 = @import("sha256").Sha256;
const practise = @import("practise.sig");
const Json = @import("json.sig").Value;
const Memory = @import("memory.sig").Memory;
const memory_now = @import("memory.sig").free;
const card = @import("card.sig");
const card_model = @import("card_model.sig");
const cards = @import("cards.sig");
const checkpoint = @import("checkpoint.sig");
const drafter = @import("drafter.sig");
const files = @import("files.sig");
const jinja = @import("jinja.sig");
const load = @import("load.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const pairs = @import("pairs.sig");
const decision = @import("decision.sig");
const prefer = @import("prefer.sig");
const reinforce = @import("reinforce.sig");
const rewards = @import("rewards.sig");
const Answers = @import("answers.sig").Answers;
const Events = @import("events.sig").Events;
const random = @import("random.sig");
const rows = @import("rows.sig");
const run_parts = @import("run_parts.sig");
const sights = @import("sights.sig");
const Saver = @import("saver.sig").Saver;
const Watch = @import("watch.sig").Watch;
const words = @import("words.sig");

/// What `--hello` says this engine follows.
pub const abilities =
    \\{"type":"hello","protocol":1,"name":"sbai-train","version":"0.1","gguf":true,"adapters":true,"next":true,"together":4,"forms":["chat","instruction","text","preference","labelled","pairs","decision"],"parameters":{"method":["qlora","lora","full","pretrain","preference","grpo"],"limit":true,"max_steps":true,"epochs":true,"context":true,"learning_rate":true,"embedding_learning_rate":true,"optimizer":["adamw_8bit","adamw","adamw_8bit_paged","adamw_paged","lion_8bit","lion_8bit_paged","muon","muon_8bit"],"offload_optimizer":true,"schedule":["linear","cosine","constant_with_warmup","constant"],"batch_size":true,"accumulation":true,"warmup_steps":true,"weight_decay":true,"beta1":true,"beta2":true,"max_gradient":true,"max_gradient_value":true,"max_gradient_leaf":true,"seed":true,"memory_budget":true,"recompute":["off","on","ram"],"packing":true,"answers_only":true,"label_smoothing":true,"base_precision":["auto","8bit"],"practise_format":["off","int4","int8","fp8","int8_rows","int4_groups","nvfp4","mxfp4","mxfp8"],"practise_distill":true,"drafter":true,"drafter_kind":["auto","small","mtp","eagle3","dspark"],"drafter_data":["dataset","generated"],"drafter_rows":true,"drafter_epochs":true,"drafter_rate":true,"drafter_tokens":true,"embedding_noise":true,"picture_size":true,"save_every":true,"save_aside":true,"keep_checkpoints":true,"evaluate_every":true,"offload":["off","auto","count"],"offload_layers":true,"prefetch":true,"patience":true,"lora_rank":true,"lora_alpha":true,"lora_dropout":true,"preference_method":["dpo","orpo","kto"],"beta":true,"dpo_loss":["sigmoid","ipo","hinge"],"kto_loss":["kto","apo_zero_unpaired"],"kto_good":true,"kto_bad":true,"generations":true,"answer_tokens":true,"match_case":true,"full_match":true,"answer_tag":true,"temperature":true,"kl":true,"kl_cap":true,"kl_cap_style":["bend","cut"],"prompt_tokens":true,"grpo_loss":["default","dapo","grpo","bnpo","dr_grpo"],"fast_sampling":true,"sampling_memory":true,"answer_from":["automatic","whole","xml","boxed","hashes","last_line","last_number"],"rewards":["number","exact","tags","pattern","length","judge"],"system_prompt":true,"similarity_scale":true,"query_prompt":true,"document_prompt":true,"question_type":["choice","score","noul"],"question":true,"options":true,"shuffle_options":true,"devices":["auto","one","layers","copies","sharded","pipeline","custom"],"layout":true,"cards":true,"shard_table":true,"event_files":true,"lora_kind":["lora","rslora","dora","pissa","loftq"],"lora_plus":true,"lora_modules":true,"lower_expert_rank":true,"lora_groups":["vision","language","attention","mlp"],"log_every":true},"sees":["qwen3_5"]}
;

/// And the kinds of models it teaches, inside the brackets of JSON.
pub const kinds = blk: {
    var s: []const u8 = "";
    // (as a GGUF names it)
    s = s ++ "\"qwen3moe\"";
    for (std.enums.values(load.Kind)) |kind| {
        s = s ++ (if (s.len == 0) "\"" else ",\"") ++ @tagName(kind) ++ "\"";
    }
    break :blk s;
};

pub const Studio = run_parts.Studio;
pub const Wish = run_parts.Wish;
pub const Error = run_parts.Error;
pub const Where = run_parts.Where;
pub const Escaped = run_parts.Escaped;
pub const Number = run_parts.Number;
pub const explain = run_parts.explain;
const clip = run_parts.clip;
const card_reserve = run_parts.card_reserve;
const F = load.F;

/// More stays free when the user asked to recompute.
const card_spare = 768 << 20;

const most_rules = 8;
/// In a result that practised a small format: the type of file for it.
pub const practice_note = "sbai-training.json";
/// Rows held out that are answered in an evaluation.
const most_held = 64;
/// Questions with their texts in a step, and in an evaluation.
const most_pairs = 4096;
const most_pairs_held = 1024;
/// Answers that the judge has at a time, and how long it may be silent.
const most_judged = 16;
const judge_ms = 300_000;

/// What learns of a model that sees: which of its two parts, and in them
/// what looks at the other words or squares, and what follows on that.
const Group = enum { vision, language, attention, mlp };
/// What Qwen3.5 has in a text for a picture.
pub const picture_pad = "<|image_pad|>";
pub const picture_sign = "<|vision_start|>" ++ picture_pad ++ "<|vision_end|>";

const Devices = enum { auto, one, layers, copies, sharded, pipeline, custom };
/// Lines side by side at most: up to two for each card.
const most_seats = 2 * cards.most;

/// What a line needs that is learned beside others. The first has the run's
/// own, and their sums are added up there.
const Seat = struct {
    room: rows.Room,
    judge: *prefer.Judge,
    decider: *decision.Head(F),
    play: *reinforce.Judge,
    unrounded: []F = &.{},
};

/// What stays on the card between two runs of one process.
pub const Kept = struct {
    card: card.Card = .{},
    /// Of the frozen matrices at the start of its memory; 0: none.
    key: u64 = 0,

    pub fn close(k: *Kept) void {
        k.card.close();
        k.key = 0;
    }
};

pub const Settings = struct {
    form: rows.Form = .chat,
    /// The model's folder, or its GGUF file.
    folder: []const u8 = "",
    /// Of an adapter to go on with.
    adapter: []const u8 = "",
    prefer: ?prefer.Way = null,
    grpo: ?reinforce.Way = null,
    system: []const u8 = "",
    /// Of `pairs`: what the cosines are multiplied with, and what stands before
    /// questions and texts.
    likeness: f64 = 20,
    heads: [2][]const u8 = .{ "", "" },
    /// Of `decision`: for rows that hold no question of their own, and
    /// whether the options of each row come in an order of its own.
    question: decision.Question = .{},
    shuffles: bool = true,
    event_files: bool = false,
    want: load.Want = undefined,
    epochs: ?f64 = null,
    steps: u64 = 60,
    context: usize = 2048,
    rate: f64 = 2e-4,
    table_rate: f64 = 0,
    kind: optimizer.Kind = .eight,
    /// Its memories wait in RAM; `short`: when the card is too small.
    states_away: enum { no, short, yes } = .no,
    /// Checkpoints are written while the training goes on.
    aside: bool = false,
    schedule: optimizer.Schedule = .linear,
    lines: u64 = 32,
    accumulation: u64 = 8,
    warmup: u64 = 5,
    decay: f64 = 0.001,
    beta1: f64 = 0.9,
    beta2: f64 = 0.999,
    max_gradient: f64 = 1,
    /// The furthest from 0 for each number, and the length of each matrix;
    /// 0: any.
    max_gradient_value: f64 = 0,
    max_gradient_leaf: f64 = 0,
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
    /// How several cards share the work, and which: none named is all.
    devices: Devices = .auto,
    layout: cards.Layout = .{},
    chosen: [cards.most]card.Card.Which = undefined,
    chosen_count: usize = 0,
    /// Copies in shares also share out the rows of the word table.
    shard_table: bool = false,
    offload: enum { off, auto, count } = .auto,
    offload_layers: u64 = 8,
    /// 0: found out while it runs.
    prefetch: u64 = 2,
    /// The matrices of the layers learn as they are after an export of this
    /// kind; and how much of the loss keeps to the model without that.
    practise: ?practise.Format = null,
    distill: f64 = 0,
    draft: ?drafter.Want = null,
    /// Adapters on experts may have a lower rank when the wanted one would
    /// take too much memory.
    lower: bool = false,
    /// The rows have pictures. Dots of their longest side at most, 0: the
    /// model's own way; and where the names of their files begin.
    pictures: bool = false,
    side: usize = 0,
    pictures_in: []const u8 = "",
};

pub const Run = struct {
    studio: Studio,
    memory: Memory = .{},
    pool: *Pool,
    folder: []const u8,
    where: Where = .best,
    /// Nothing is trained: what a checkpoint holds becomes a result of its
    /// own, in the folder "result-STEP".
    only_result: bool = false,
    s: Settings = .{},
    /// For people, when something went wrong.
    why: []const u8 = "",
    text: [256 << 10]u8 = undefined,
    reason: [600]u8 = undefined,
    said: [700]u8 = undefined,
    config: files.Map = .{},
    loaded: load.Loaded = .{},
    earlier: load.Earlier = .{},
    judge: prefer.Judge = undefined,
    /// Where the answers to other prompts are put together.
    other_room: rows.Room = undefined,
    good_of: []const bool = &.{},
    // Questions and their texts.
    match: pairs.Judge(F) = undefined,
    texts: [][]const u32 = &.{},
    // Questions with options. `still` is the matrix that the answers are read
    // with: it does not learn.
    frame: decision.Frame = .{},
    decider: decision.Head(F) = undefined,
    still: ?u32 = null,
    held_stream: ?*rows.Stream = null,
    room: *const rows.Room = undefined,
    // Answers that the model gives and learns from.
    answers: Answers = .{},
    patterns: rewards.Patterns = .{},
    play: reinforce.Judge = undefined,
    /// Its row of each prompt that is answered, and the reward of each answer.
    asked: []u32 = &.{},
    prompts: [][]const u32 = &.{},
    worth: []f64 = &.{},
    /// What each rule gave in all.
    by_rule: [most_rules]f64 = @splat(0),
    /// Prompts with their answers, as rows to learn.
    tried: rows.Rows = .{},
    tried_tokens: []u32 = &.{},
    tried_order: []u32 = &.{},
    tried_stream: rows.Stream = undefined,
    reply: []u8 = &.{},
    ends: [16]u32 = undefined,
    ends_n: usize = 0,
    judged: u64 = 0,
    /// The judge did not answer in time.
    silent: bool = false,
    warned: bool = false,
    /// What the adapter is compared with.
    reference: model.With = .none,
    most: usize = 0,
    events: Events = .{},
    starts_said: u64 = 0,
    words: words.Words = .{},
    template: jinja.Template = .{},
    learn: rows.Rows = .{},
    held: rows.Rows = .{},
    /// Of both; pictures may lie in them.
    row_files: [2]files.Map = @splat(.{}),
    sights: sights.Sights = .{},
    states: []optimizer.State = &.{},
    /// What each matrix's gradient is multiplied with, when it has a limit of
    /// its own.
    leaves: []f64 = &.{},
    muon: optimizer.Muon = .{},
    best: [][]F = &.{},
    /// What the model says without rounding, for the line that is learned.
    unrounded: []F = &.{},
    pieces: [][]u8 = &.{},
    header: []u8 = &.{},
    head: checkpoint.Head = .{ .fingerprint = 0 },
    /// Where the result goes, in the run's folder.
    place: []const u8 = "result",
    saver: Saver = .{},
    card: card.Card = .{},
    /// Where the card waits for the next run; null: there is none.
    kept: ?*Kept = null,
    /// `toCard`: there is a card, and it has too little memory.
    no_room: bool = false,
    /// Of what lies in the card's memory from the run before.
    was: u64 = 0,
    gauge: ?card.Gauge = null,
    gauge_at: u64 = 0,
    on_card: bool = false,
    copying: f64 = 0,
    waiting: f64 = 0,
    engine: card_model.Engine = undefined,
    /// The engine above and those on other cards.
    cards: cards.Cards = .{},
    seats: []Seat = &.{},
    // Of each seat: its line, how it is learned, its loss, and its texts.
    lines: [most_seats]model.Line = undefined,
    hows: [most_seats]model.Learn = undefined,
    losses: [most_seats]f64 = undefined,
    spans: [most_seats][2]usize = undefined,
    wish: Wish = .go_on,
    wish_at: u64 = 0,
    last_loss: f64 = 0,

    const Common = run_parts.Parts(Run);
    pub const say = Common.say;
    pub const phase = Common.phase;
    pub const log = Common.log;
    pub const bye = Common.bye;
    pub const look = Common.look;
    pub const enough = Common.enough;
    const path = Common.path;
    pub const refuse = Common.refuse;
    const whole = Common.whole;
    const number = Common.number;
    const stay = Common.stay;
    pub const blame = Common.blame;
    pub const gather = Common.gather;
    pub const save = Common.save;
    pub const settle = Common.settle;
    pub const finish = Common.finish;
    pub fn paramList(r: *const Run) []model.Param(F) {
        return r.loaded.model.params;
    }
    pub fn layerCount(r: *const Run) usize {
        return r.loaded.model.shape.layers;
    }

    /// Does the whole run; the last line is the caller's when it fails.
    pub fn go(r: *Run, from: ?u64) Error!void {
        defer r.shut();
        r.wake();
        r.phase("starting", "Reading the settings");
        try r.settings();
        try r.expertRoom(from);
        r.phase("loading_model", "Reading the weights");
        r.loaded.open(&r.memory, r.pool, r.s.folder, r.s.want) catch |e| {
            if (e != error.NotEnoughMemory) r.why = r.loaded.why;
            return e;
        };
        try r.expertRank(from);
        try r.fits();
        r.s.context = @min(r.s.context, r.loaded.config.context);
        if (r.s.grpo) |g| if (g.longest >= r.s.context) return r.refuse("The longest answer must be shorter than the texts this model was made for");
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
        if (r.wish == .go_on and r.s.draft == null) r.keepCard();
    }
    /// Takes the card as the run before left it.
    pub fn wake(r: *Run) void {
        if (r.kept) |k| if (k.card.context != null) {
            k.card.moveTo(&r.card);
            r.was = k.key;
            k.key = 0;
        };
        // Some memory stays for the rest of the computer.
        if (memory_now()) |free| r.memory.limit = free -| (1 << 30);
    }
    /// For the next run.
    pub fn keepCard(r: *Run) void {
        if (!r.on_card) return;
        // Others may not find theirs again.
        if (r.cards.count != 1) return;
        const k = r.kept orelse return;
        k.key = r.stillKey();
        if (k.key != 0) r.card.rest(&k.card);
    }
    pub fn shut(r: *Run) void {
        // Its words come before the last line, which is the caller's.
        r.settle() catch {};
        r.gauge = null;
        r.cards.close();
        r.card.close();
        r.loaded.close();
        r.earlier.close();
        r.config.close();
        r.events.close();
        r.patterns.close();
        for (&r.row_files) |*x| x.close();
    }
    /// The same for two runs only when the matrices that do not learn lie
    /// alike on the card; 0: they cannot be used again.
    fn stillKey(r: *const Run) u64 {
        const a = r.s.want.adapter orelse return 0;
        const e = &r.engine;
        // Some starts of an adapter change the matrices.
        if ((a.kind != .lora and a.kind != .dora) or e.plan.away > 0 or e.still_bytes == 0) return 0;
        const w = &r.loaded.weights;
        var h = std.hash.Wyhash.init(r.s.folder.len);
        h.update(r.s.folder);
        for (w.maps[0..w.count]) |*file| {
            if (file.written == 0) return 0;
            for ([_]u64{ file.bytes.len, file.written }) |x| h.update(std.mem.asBytes(&x));
        }
        const m = &r.loaded.model;
        for ([_]u64{ e.still_bytes, @intFromBool(e.plan.vectors), @backingInt(std.meta.activeTag(m.table)), if (m.shape.tied) 0 else @backingInt(std.meta.activeTag(m.out)) }) |x| h.update(std.mem.asBytes(&x));
        for (m.layers) |*l| {
            var matrices = l.all();
            while (matrices.next()) |x| for ([_]u64{ @backingInt(std.meta.activeTag(x.weight)), x.out, x.in }) |y| h.update(std.mem.asBytes(&y));
        }
        return h.final() | 1;
    }
    /// The card's memory for this run. What the run before left there is used
    /// when it is the same.
    fn device(r: *Run) card.Error!card.Device {
        const c = &r.card;
        const e = &r.engine;
        if (c.memory != 0) {
            if (r.was != 0 and r.was == r.stillKey()) if (if (e.d.used <= c.memory_bytes) c.again() else c.grow(e.d.used, e.still_bytes)) |d| {
                e.still_there = true;
                r.log("info", "The model is still on the card from the run before ({d} MB)", .{e.still_bytes >> 20});
                return d;
            };
            c.give();
        }
        return c.load(e.d.used);
    }

    /// What cannot be done yet with this kind of model.
    pub fn fits(r: *Run) Error!void {
        const s = &r.s;
        const kind = r.loaded.config.kind;
        if (s.draft) |*d| {
            const own = r.loaded.weights.has("mtp.fc.weight");
            if (d.kind == .auto) d.kind = if (kind == .qwen3_5) .mtp else .eagle3;
            switch (kind) {
                .llama, .mistral, .qwen2, .qwen3, .granite => {},
                .qwen3_5 => if (d.kind != .mtp) return r.refuse("Qwen3.5 guesses with a head of its own: choose the kind MTP for its drafter"),
                else => return r.refuse("A drafter can be trained for Llama, Mistral, Qwen2, Qwen3, Qwen3.5 and Granite; not for this kind of model"),
            }
            if (d.kind == .mtp and !own) return r.refuse("Only the MTP head of Qwen3.5 can be trained. Choose another kind of drafter");
            if (d.kind == .mtp and kind != .qwen3_5) return r.refuse("Only the MTP head of Qwen3.5 can be trained. Choose another kind of drafter");
            if (d.kind == .mtp and d.generated) return r.refuse("Qwen3.5 cannot write answers during a training: let its drafter learn from the rows");
            if (d.kind == .dspark and kind != .qwen3) return r.refuse("DSpark is made for Qwen3. Choose another kind of drafter");
        }
        if (kind != .qwen3_5) return;
        if (s.grpo != null) return r.refuse("Learning from rewards cannot be done with Qwen3.5 yet. Choose QLoRA or LoRA");
        if (s.prefer != null) return r.refuse("Preferences cannot be learned with Qwen3.5 yet. Choose QLoRA or LoRA");
        if (s.practise != null) return r.refuse("A small format cannot be practised with Qwen3.5 yet");
        // Its modules may have become more.
        s.want.adapter = r.loaded.want.adapter;
    }

    /// Bytes on the card, or in RAM, for each number that learns.
    fn bytesPerNumber(r: *const Run) usize {
        const n = 1 << 20;
        const states = if (r.s.states_away == .yes) 0 else optimizer.places(r.s.kind, n).bytes;
        // Itself, as the products read it, and its gradient.
        return 4 + 2 + 4 + (states + n - 1) / n;
    }
    const rank_note = "expert_rank";
    /// How many numbers the adapters on experts may have: what learns takes
    /// at most half of the memory, the rest is for the work and the matrices.
    /// A run that goes on keeps the rank that it began with.
    fn expertRoom(r: *Run, from: ?u64) Error!void {
        const s = &r.s;
        if (!s.lower or s.want.adapter == null or s.want.earlier != null) return;
        if (from != null) {
            var b: [4096]u8 = undefined;
            var map = files.Map.open(try r.path(&b, rank_note)) catch return;
            defer map.close();
            const rank = std.fmt.parseInt(usize, std.mem.trim(u8, map.bytes, " \r\n"), 10) catch return error.Damaged;
            if (rank == 0 or rank > s.want.adapter.?.rank) return error.Damaged;
            s.want.adapter.?.expert_rank = rank;
            return;
        }
        var room: u64 = r.memory.limit -| r.memory.used;
        if (r.where != .processor) {
            if (r.card.context == null) r.card.open() catch {};
            if (r.card.context != null) room = (r.card.free() catch 0) + r.card.memory_bytes -| card_reserve;
        }
        if (s.budget > 0) room = @min(room, s.budget);
        s.want.lower = true;
        s.want.expert_numbers = @intCast(room / 2 / r.bytesPerNumber());
    }
    /// What `load` chose is said, and kept for a run that goes on.
    fn expertRank(r: *Run, from: ?u64) Error!void {
        const s = &r.s;
        if (s.want.adapter == null) return;
        s.want.adapter = r.loaded.want.adapter;
        const a = &s.want.adapter.?;
        if (from != null or !s.want.lower or a.expert_rank == 0 or a.expert_rank == a.rank) return;
        r.log("warning", "The adapters on the experts have rank {d} and not {d}: with that they would take more than half of the memory", .{ a.expert_rank, a.rank });
        var b: [4096]u8 = undefined;
        var text: [20]u8 = undefined;
        var out = try files.Out.make(try r.path(&b, rank_note));
        defer out.close();
        try out.put(std.fmt.bufPrint(&text, "{d}\n", .{a.expert_rank}) catch unreachable);
        try out.end();
    }

    // ── Speaking ────────────────────────────────────────────────────────

    fn starting(raw: *anyopaque, done: usize, total: usize) bool {
        const r: *Run = @ptrCast(@alignCast(raw));
        const now = r.studio.now(r.studio.context);
        if (now -% r.starts_said >= 500) {
            r.starts_said = now;
            r.say("{{\"type\":\"phase\",\"phase\":\"preparing\",\"message\":\"Working out where the adapter begins\",\"done\":{d},\"total\":{d}}}", .{ done, total });
        }
        return r.look() != .go_on;
    }

    // ── Getting ready ───────────────────────────────────────────────────

    pub fn settings(r: *Run) Error!void {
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
        const method = std.meta.stringToEnum(enum { qlora, lora, full, pretrain, preference, grpo }, t.get("method").word()) orelse return r.refuse("This method cannot be done yet");
        if (method == .pretrain and s.form != .text) return r.refuse("Continued pretraining needs rows with text");
        const judged = s.form == .preference or s.form == .labelled;
        if ((method == .preference) != judged) return r.refuse(if (method == .preference) "Preferences need rows with a good and a bad answer, or answers marked good or bad" else "Rows with good and bad answers are for the method Preferences");
        if (method == .grpo and s.form != .instruction) return r.refuse("Learning from rewards needs rows with a question and its right answer");
        if (s.form == .pairs and method != .qlora and method != .lora and method != .full) return r.refuse("Rows with a question and the text that belongs to it train a model for searching: choose QLoRA, LoRA or Full");
        if (s.form == .decision) {
            if (method != .qlora and method != .lora and method != .full) return r.refuse("A decision model is trained with QLoRA, LoRA or Full");
            const kind = t.get("question_type");
            const asks = t.get("question");
            const list = t.get("options");
            const a = asks.text(try r.memory.take(u8, asks.raw.len + 1)) catch "";
            const given = list.text(try r.memory.take(u8, list.raw.len + 1)) catch "";
            s.question = decision.Question.told(&r.memory, if (kind.there()) std.meta.stringToEnum(decision.Type, kind.word()) orelse return r.refuse("This type of question is not known") else .choice, a, given) catch |e| {
                if (e == error.NotEnoughMemory) return error.NotEnoughMemory;
                return r.refuse("The options cannot be used. Write them one after the other with ; between them: 2 to 52 for a choice, 2 to 10 levels for a score, and yes and no for a yes-or-no question");
            };
            s.shuffles = t.get("shuffle_options").yes(true);
        }
        if (method == .full and r.s.adapter.len > 0) return r.refuse("An adapter cannot be trained in full. Choose LoRA or QLoRA");
        if (method == .preference) {
            var way: prefer.Way = .{ .beta = number(t, "beta", 0.1), .good = number(t, "kto_good", 1), .bad = number(t, "kto_bad", 1) };
            if (!(way.beta > 0)) return r.refuse("Beta must be above 0");
            inline for (.{ .{ "preference_method", "method" }, .{ "dpo_loss", "dpo" }, .{ "kto_loss", "kto" } }) |x| {
                const v = t.get(x[0]);
                if (v.there()) @field(way, x[1]) = std.meta.stringToEnum(@FieldType(prefer.Way, x[1]), v.word()) orelse return r.refuse("This way of learning from preferences is not known");
            }
            if (s.form == .labelled and way.method != .kto) return r.refuse("Answers marked good or bad are for KTO. DPO and ORPO need a good and a bad answer to the same prompt");
            s.prefer = way;
        }
        if (method == .preference or method == .grpo) {
            const system = t.get("system_prompt");
            if (system.there()) s.system = system.text(try r.memory.take(u8, system.raw.len + 1)) catch return r.refuse("The system prompt cannot be read");
        }
        if (t.get("limit").is("epochs")) s.epochs = t.get("epochs").float() orelse 3;
        s.steps = whole(t, "max_steps", 60);
        s.context = @intCast(@max(16, whole(t, "context", 2048)));
        const longest = s.context;
        s.rate = number(t, "learning_rate", 2e-4);
        s.table_rate = number(t, "embedding_learning_rate", 0);
        const named = if (t.get("optimizer").there()) t.get("optimizer").word() else "adamw_8bit";
        const paged = std.mem.endsWith(u8, named, "_paged");
        const plain = named[0 .. named.len - if (paged) "_paged".len else 0];
        s.kind = if (std.mem.eql(u8, plain, "adamw")) .full else if (std.mem.eql(u8, plain, "adamw_8bit")) .eight else if (std.mem.eql(u8, plain, "lion_8bit")) .lion else if (std.mem.eql(u8, named, "muon")) .muon else if (std.mem.eql(u8, named, "muon_8bit")) .muon8 else return r.refuse("This optimizer cannot be used yet");
        s.states_away = if (t.get("offload_optimizer").yes(false)) .yes else if (paged) .short else .no;
        if (s.kind == .lion) r.log("info", "Lion usually needs a learning rate 3 to 10 times lower than AdamW, and a second beta of 0.99", .{});
        if (t.get("schedule").there()) s.schedule = std.meta.stringToEnum(optimizer.Schedule, t.get("schedule").word()) orelse return r.refuse("This schedule cannot be used yet");
        s.accumulation = @max(1, whole(t, "accumulation", 8));
        s.lines = @max(1, whole(t, "batch_size", 4)) * s.accumulation;
        if (method == .grpo) try r.rewarding(t, all.get("rewards"));
        if (s.form == .pairs) try r.pairing(t);
        s.warmup = whole(t, "warmup_steps", 5);
        s.decay = number(t, "weight_decay", 0.001);
        if (s.kind.turns()) r.log("info", "Muon turns the matrices, with a memory of 0.95; vectors and the word table learn with AdamW", .{});
        s.beta1 = number(t, "beta1", 0.9);
        s.beta2 = number(t, "beta2", if (s.kind == .lion) 0.99 else 0.999);
        s.max_gradient = number(t, "max_gradient", 1);
        s.max_gradient_value = number(t, "max_gradient_value", 0);
        s.max_gradient_leaf = number(t, "max_gradient_leaf", 0);
        if (!(s.max_gradient_value >= 0 and s.max_gradient_leaf >= 0)) return r.refuse("The limits of the gradient cannot be below 0");
        s.seed = whole(t, "seed", 3407);
        s.recompute = std.meta.stringToEnum(model.Recompute, t.get("recompute").word()) orelse .on;
        try r.sharing(t);
        s.packing = t.get("packing").yes(true);
        s.answers_only = t.get("answers_only").yes(true);
        s.smoothing = number(t, "label_smoothing", 0);
        s.noise = number(t, "embedding_noise", 0);
        s.save_every = whole(t, "save_every", 0);
        s.keep = @intCast(whole(t, "keep_checkpoints", 2));
        s.aside = t.get("save_aside").yes(false);
        s.evaluate_every = number(t, "evaluate_every", 0);
        s.patience = whole(t, "patience", 0);
        s.budget = @intFromFloat(std.math.clamp(number(t, "memory_budget", 0), 0, 1024) * (1 << 30));
        if (t.get("offload").there()) s.offload = std.meta.stringToEnum(@TypeOf(s.offload), t.get("offload").word()) orelse return r.refuse("This way to keep layers in RAM is not known");
        s.offload_layers = whole(t, "offload_layers", 8);
        s.prefetch = @min(8, whole(t, "prefetch", 2));
        s.log_every = @max(1, whole(all.get("logging"), "log_every", 1));
        s.event_files = all.get("logging").get("event_files").yes(false);
        if (t.get("practise_format").there() and !t.get("practise_format").is("off")) {
            const format = practise.Format.fromWord(t.get("practise_format").word()) orelse return r.refuse("This small format cannot be practised");
            if (s.form == .decision) return r.refuse("A decision model cannot practise a small format yet");
            if (method == .qlora or method == .preference or method == .grpo) return r.refuse("Practising a small format begins with a model in 16 bits: choose LoRA, Full or Continued pretraining");
            s.practise = format;
            s.distill = number(t, "practise_distill", 0);
            if (!(s.distill >= 0 and s.distill <= 1)) return r.refuse("The share of the unrounded model must be from 0 to 1");
            if (s.distill > 0 and s.form == .pairs) return r.refuse("Following the unrounded model needs answers in words, which these rows do not have");
            r.log("info", "The model learns as it will be after an export to {s}", .{s.practise.?.label()});
        }
        if (t.get("drafter").yes(false)) {
            if ((method != .qlora and method != .lora and method != .full) or s.form == .pairs or s.form == .decision) return r.refuse("A drafter can be trained after QLoRA, LoRA or Full, on conversations");
            if (load.Weights.isGguf(s.folder)) return r.refuse("A drafter is cut out of the original model: choose its folder, not a GGUF file");
            const kind: drafter.Kind = if (!t.get("drafter_kind").there()) .auto else for (std.enums.values(drafter.Kind)) |k| {
                if (t.get("drafter_kind").is(@tagName(k))) break k;
            } else return r.refuse("This kind of drafter cannot be trained");
            s.draft = .{ .kind = kind, .generated = t.get("drafter_data").is("generated"), .rows = @intCast(@max(1, whole(t, "drafter_rows", 2000))), .epochs = number(t, "drafter_epochs", 1), .rate = number(t, "drafter_rate", 0), .ahead = @intCast(std.math.clamp(whole(t, "drafter_tokens", 3), 1, 16)) };
            if (!(s.draft.?.epochs > 0 and s.draft.?.rate >= 0)) return r.refuse("The drafter needs passes above 0 and a learning rate that is not below 0");
        }
        s.want = .{ .adapter = null, .seed = s.seed, .vectors = s.form == .pairs, .states = true, .longest = longest };
        if (all.get("dataset").get("pictures").yes(false)) {
            if (s.form != .chat or (method != .qlora and method != .lora)) return r.refuse("Rows with pictures can be learned from conversations, with QLoRA or LoRA");
            if (load.Weights.isGguf(s.folder)) return r.refuse("A GGUF file holds no part that sees. Choose the folder of the original model");
            if (s.draft != null) return r.refuse("A drafter cannot be trained from rows with pictures. Switch one of the two off");
            s.pictures = true;
            s.side = @intCast(whole(t, "picture_size", 0));
            if (s.side != 0 and (s.side < 256 or s.side > 2048)) return r.refuse("The size of pictures must be from 256 to 2048, or 0 for the model's own way");
            const place = all.get("dataset").get("folder");
            s.pictures_in = r.folder;
            if (place.raw.len > 2) s.pictures_in = place.text(try r.memory.take(u8, place.raw.len)) catch return r.refuse("The folder of the pictures has no readable name");
            // How large they are is known when the rows are read.
            s.want.squares = 4;
            if (s.packing) r.log("info", "Rows with pictures are not joined", .{});
            s.packing = false;
        }
        if (method == .full) return;
        const l = all.get("lora");
        s.dropout = number(l, "lora_dropout", 0);
        if (s.practise != null and s.dropout > 0) {
            s.dropout = 0;
            r.log("warning", "Dropout is left out: the adapter is rounded together with the model, as in the export", .{});
        }
        s.plus = number(l, "lora_plus", 0);
        s.want.small = if (method == .qlora or method == .preference or method == .grpo) .q4_0 else null;
        const held = t.get("base_precision");
        if (held.there() and !held.is("auto")) {
            if (!held.is("8bit")) return r.refuse("The model can wait in memory as the method has it, or in 8 bits");
            if (method == .full or method == .pretrain) return r.refuse("All weights learn here, and those need all their bits: 8 bits are for the model under an adapter");
            if (s.practise != null) return r.refuse("Practising a small format begins with a model in 16 bits");
            s.want.small = .q8_0;
        }
        if (s.adapter.len > 0) {
            const e = &r.earlier;
            if (s.pictures and (e.adapter.table or e.adapter.out)) return r.refuse("With pictures the word table cannot learn, and this adapter has one of its own");
            if (s.form == .decision and (e.adapter.table or e.adapter.out)) return r.refuse("A decision model reads its answers with the word table as it is, and this adapter has one of its own");
            if (!s.pictures and e.adapter.parts.count() > 0) return r.refuse("This adapter has layers that see: it can only go on with rows that have pictures");
            s.want.adapter = e.adapter;
            s.want.earlier = e;
            r.log("info", "It goes on with the adapter as it is: rank {d}, alpha {d}, its own layers{s}. The settings for new adapters are not used, except dropout and LoRA+", .{ e.adapter.rank, e.adapter.alpha, if (e.adapter.kind == .dora) ", DoRA" else "" });
            return;
        }
        s.lower = l.get("lower_expert_rank").yes(false);
        const kind = l.get("lora_kind");
        var a: load.Adapter = .{ .rank = @intCast(whole(l, "lora_rank", 16)), .alpha = number(l, "lora_alpha", 32), .root = kind.is("rslora") };
        if (l.get("lora_modules").isArray()) {
            a.modules = .empty;
            var it = l.get("lora_modules").items();
            while (it.next()) |x| {
                if (x.is("all-linear")) a.modules = .full else if (x.is("embed_tokens")) a.table = true else if (x.is("lm_head")) a.out = true else a.modules.insert(std.meta.stringToEnum(model.Module, x.word()) orelse return r.refuse("One of the chosen layers is not in this model"));
            }
        }
        if (l.get("lora_groups").isArray()) {
            var groups: std.EnumSet(Group) = .empty;
            var it = l.get("lora_groups").items();
            while (it.next()) |x| groups.insert(std.meta.stringToEnum(Group, x.word()) orelse return r.refuse("One of the chosen parts is not in this model"));
            const looks = groups.contains(.attention);
            const thinks = groups.contains(.mlp);
            a.modules = .empty;
            if (groups.contains(.language)) for (std.enums.values(model.Module)) |x| {
                const inner = x == .gate_proj or x == .up_proj or x == .down_proj;
                if (if (inner) thinks else looks) a.modules.insert(x);
            };
            if (groups.contains(.vision)) a.parts = .init(.{ .qkv = looks, .proj = looks, .linear_fc1 = thinks, .linear_fc2 = thinks });
            if (a.modules.count() + a.parts.count() == 0) return r.refuse("Choose what learns: the part for pictures or the one for words, and in it attention or what follows it");
            if (a.parts.count() > 0 and !s.pictures) return r.refuse("The part that sees can only learn from rows with pictures");
        }
        if (s.pictures and (a.table or a.out)) return r.refuse("With pictures the word table cannot learn. Leave out embed_tokens and lm_head");
        if (kind.there() and !kind.is("rslora")) a.kind = std.meta.stringToEnum(@TypeOf(a.kind), kind.word()) orelse return r.refuse("This kind of adapter cannot be trained yet");
        if (s.form == .pairs and a.out) return r.refuse("Vectors are made without the layer lm_head: it cannot learn from these rows");
        if (s.form == .decision and (a.table or a.out)) return r.refuse("A decision model reads its answers with the word table as it is. Leave out embed_tokens and lm_head");
        if (a.parts.count() > 0 and (a.kind == .pissa or a.kind == .loftq)) return r.refuse("In the layers that see an adapter can be LoRA, rsLoRA or DoRA");
        if (s.practise) |format| if (a.kind == .dora) if (format.kind()) |k| if (k.scales() != .number) return r.refuse("DoRA's lengths move the steps of this small format. Choose LoRA, or FP8, INT8 or INT4");
        if (a.kind == .loftq and s.want.small == null) return r.refuse("LoftQ makes up for the rounding of the model: choose QLoRA, or another kind of adapter");
        s.want.adapter = a;
    }
    /// How several cards share the work.
    fn sharing(r: *Run, t: Json) Error!void {
        const s = &r.s;
        const way = t.get("devices");
        if (way.is("tensor") or way.is("context") or way.is("experts")) return r.refuse("Tensors, context and experts cannot be shared out while a model learns. Choose copies, copies in shares, layers or a pipeline");
        if (way.there()) s.devices = std.meta.stringToEnum(Devices, way.word()) orelse return r.refuse("This way to use several graphics cards is not known");
        if (s.devices == .custom) {
            const v = t.get("layout");
            const text: []const u8 = if (v.isString()) v.text(try r.memory.take(u8, v.raw.len)) catch return r.refuse("The layout of the graphics cards cannot be read") else "";
            var why: []const u8 = "";
            s.layout = cards.Layout.read(text, &why) orelse return r.refuse(why);
        }
        s.shard_table = t.get("shard_table").yes(false);
        var it = t.get("cards").items();
        while (it.next()) |x| {
            if (s.chosen_count == s.chosen.len) return r.refuse("A run uses 8 graphics cards at most");
            const name = if (x.isString()) x.word() else x.raw;
            s.chosen[s.chosen_count] = card.Card.Which.read(name) orelse return r.refuse("One of the chosen graphics cards has a name that is not known");
            s.chosen_count += 1;
        }
    }
    /// A small file that belongs to the adapter or its model.
    fn beside(r: *Run, name: []const u8) ?files.Map {
        var b: [4096]u8 = undefined;
        for ([_][]const u8{ r.s.adapter, r.s.folder }) |folder| {
            if (folder.len == 0) continue;
            const at = files.join(&b, folder, name) catch continue;
            if (files.exists(at)) return files.Map.open(at) catch continue;
        }
        return null;
    }
    /// The settings of learning to find, and how the model's own files say
    /// that a text becomes a vector.
    fn pairing(r: *Run, t: Json) Error!void {
        const s = &r.s;
        if (s.lines < 2) return r.refuse("Take at least 2 rows a step: each question learns from the texts of the others");
        if (s.lines > most_pairs) return r.refuse("A step can compare 4096 rows at most");
        s.likeness = number(t, "similarity_scale", 20);
        if (!(s.likeness > 0 and s.likeness <= 200)) return r.refuse("The scale of the similarity must be above 0 and at most 200");
        if (number(t, "label_smoothing", 0) > 0) r.log("info", "Label smoothing is not used with these rows", .{});
        var known = r.beside("modules.json") orelse files.Map{};
        defer known.close();
        if (known.bytes.len == 0) r.log("info", "The model's files do not say how a text becomes a vector: it is taken from the last word, as in Qwen3-Embedding", .{});
        var it = Json.parse(known.bytes).items();
        while (it.next()) |x| {
            const kind = x.get("type").word();
            if (std.mem.endsWith(u8, kind, ".Transformer") or std.mem.endsWith(u8, kind, ".Normalize")) continue;
            if (!std.mem.endsWith(u8, kind, ".Pooling")) return r.refuse("This model has a part behind its layers that cannot be trained here");
            const at = x.get("path").word();
            var b: [300]u8 = undefined;
            var c: files.Map = .{};
            defer c.close();
            if (at.len > 0 and at[0] != '.' and std.mem.indexOfAny(u8, at, "/\\:") == null) c = r.beside(std.fmt.bufPrint(&b, "{s}/config.json", .{at}) catch "") orelse .{};
            const how = Json.parse(c.bytes);
            if (!how.get("pooling_mode_lasttoken").yes(false) and !how.get("pooling_mode").is("lasttoken")) return r.refuse("This model makes its vectors in another way than from the last word. Models such as Qwen3-Embedding can be trained");
        }
        var own = r.beside("config_sentence_transformers.json") orelse files.Map{};
        defer own.close();
        const prompts = Json.parse(own.bytes).get("prompts");
        for (&s.heads, [_][]const u8{ "query", "document" }, [_][]const u8{ "query_prompt", "document_prompt" }) |*head, theirs, ours| {
            // An empty one counts as not given.
            const v = if (t.get(ours).raw.len > 2) t.get(ours) else prompts.get(theirs);
            if (!v.there()) continue;
            const room = try r.memory.take(u8, v.raw.len);
            const text = v.text(room) catch return r.refuse("The text before questions or before texts cannot be read");
            // Without escapes it lies in the file, which is closed.
            if (text.ptr != room.ptr) @memcpy(room[0..text.len], text);
            head.* = room[0..text.len];
        }
        r.log("info", "Before a question stands \"{s}\", before a text \"{s}\"", .{ clip(s.heads[0], 300), clip(s.heads[1], 300) });
    }
    /// The settings of learning from rewards.
    fn rewarding(r: *Run, t: Json, given: Json) Error!void {
        const s = &r.s;
        var g: reinforce.Way = .{ .each = @intCast(whole(t, "generations", 4)), .longest = @intCast(whole(t, "answer_tokens", 256)), .temperature = number(t, "temperature", 1) };
        if (g.each < 2 or g.each > 64) return r.refuse("Give 2 to 64 answers to each prompt");
        if (g.longest < 1 or g.longest >= s.context) return r.refuse("The longest answer must be shorter than the context");
        if (!(g.temperature > 0)) return r.refuse("The temperature must be above 0");
        if (s.lines % g.each != 0) return r.refuse("Rows at once times batches must be a multiple of the answers to each prompt");
        const kl = number(t, "kl", 0);
        if (kl < 0) return r.refuse("The pull to the start cannot be below 0");
        if (kl > 0) g.kl = kl;
        g.kl_cap = number(t, "kl_cap", 0);
        if (!(g.kl_cap >= 0)) return r.refuse("The largest pull of a word cannot be below 0");
        if (t.get("kl_cap_style").there()) g.kl_cap_style = std.meta.stringToEnum(reinforce.CapStyle, t.get("kl_cap_style").word()) orelse return r.refuse("This way to limit the pull to the start is not known");
        g.prompt = @intCast(whole(t, "prompt_tokens", 0));
        if (t.get("grpo_loss").there()) g.loss = std.meta.stringToEnum(reinforce.Loss, t.get("grpo_loss").word()) orelse return r.refuse("This loss for learning from rewards is not known");
        if (t.get("fast_sampling").yes(false)) g.share = std.math.clamp(number(t, "sampling_memory", 0.5), 0.1, 0.95);
        const from = given.get("answer_from");
        if (from.there()) g.from = std.meta.stringToEnum(rewards.From, from.word()) orelse return r.refuse("This place of the answer is not known");
        const tag = t.get("answer_tag");
        const name: []const u8 = if (tag.isString()) tag.text(try r.memory.take(u8, tag.raw.len)) catch return r.refuse("The name of the answer's tags cannot be read") else "";
        if (name.len > rewards.most_tag) return r.refuse("The name of the answer's tags is too long");
        const strict = t.get("match_case").yes(false);
        const part = !t.get("full_match").yes(true);
        const rules = try r.memory.take(rewards.Rule, most_rules);
        var n: usize = 0;
        var any = false;
        var it = given.get("list").items();
        while (it.next()) |x| : (n += 1) {
            if (n == rules.len) return r.refuse("There are more than 8 rewards");
            const kind = std.meta.stringToEnum(rewards.Kind, x.get("kind").word()) orelse return r.refuse("One of the rewards is not known");
            const text = x.get(if (kind == .judge) "wants" else "pattern");
            rules[n] = .{ .kind = kind, .weight = number(x, "weight", 1), .value = number(x, "value", 0), .text = if (text.there()) text.text(try r.memory.take(u8, text.raw.len)) catch return r.refuse("The text of a reward cannot be read") else "", .strict = strict, .part = part, .tag = name };
            any = any or rules[n].weight != 0;
            if (kind == .pattern and rules[n].text.len == 0) return r.refuse("A reward needs its pattern");
            if (kind == .length and !(rules[n].value > 0)) return r.refuse("The reward for short answers needs a length above 0");
            const why = try rules[n].ready(&r.patterns) orelse continue;
            r.why = std.fmt.bufPrint(&r.said, "This pattern of a reward cannot be read: {s}", .{clip(why, 400)}) catch "A pattern of a reward cannot be read";
            return error.Refused;
        }
        if (!any) return r.refuse("At least one reward with a weight other than 0 is needed");
        g.rules = rules[0..n];
        s.grpo = g;
    }
    /// The run begins with the adapter in `s.folder`.
    fn goOn(r: *Run, m: Json) Error!void {
        const s = &r.s;
        s.adapter = s.folder;
        r.earlier.open(&r.memory, s.adapter, &r.why) catch |e| return e;
        // The studio may know better where the base model is now.
        const given = m.get("base");
        s.folder = r.earlier.base;
        if (given.isString() and given.raw.len > 2) {
            s.folder = given.text(try r.memory.take(u8, given.raw.len)) catch return r.refuse("The base model's folder has no readable name");
            if (!std.mem.eql(u8, s.folder, r.earlier.base)) r.log("info", "The base model is {s}; the adapter names {s}", .{ clip(s.folder, 300), clip(r.earlier.base, 300) });
        }
        var b: [4096]u8 = undefined;
        if ((load.Weights.isGguf(s.folder) and files.exists(s.folder)) or files.exists(try files.join(&b, s.folder, "config.json"))) return;
        r.why = std.fmt.bufPrint(&r.said, "The adapter belongs to the model {s}, which is not on this computer at that place", .{s.folder[0..@min(500, s.folder.len)]}) catch "The adapter's base model is not on this computer";
        return error.Refused;
    }

    pub fn data(r: *Run) Error!void {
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
        if (r.s.form != .text and r.s.form != .pairs and r.words.template.len > 0) r.template.read(r.words.template) catch |e| {
            r.why = r.template.problem();
            return e;
        };
        var how: rows.How = .{ .form = r.s.form, .ask = r.s.grpo != null, .context = r.s.context - if (r.s.grpo) |g| g.longest else 0, .answers_only = r.s.answers_only, .system = r.s.system, .heads = r.s.heads, .alone = if (r.s.prefer) |p| p.method == .kto else false };
        if (r.s.grpo) |g| if (g.prompt > 0) {
            how.context = @min(how.context, g.prompt);
        };
        if (r.s.pictures) how.sights = try r.looking();
        if (r.s.form == .decision) {
            r.frame = decision.Frame.init(&r.memory, &r.words, &r.template) catch |e| {
                if (e == error.NotEnoughMemory) return error.NotEnoughMemory;
                return r.refuse(if (e == error.LettersSplit) "This model has no single word for each letter, which the options need" else "The model's chat template cannot hold a question with options");
            };
            how.decide = .{ .frame = &r.frame, .usual = &r.s.question, .seed = if (r.s.shuffles) r.s.seed else null };
        }
        r.row_files[0] = try files.Map.open(try r.path(&b, "rows.jsonl"));
        const text = &r.row_files[0];
        const held = &r.row_files[1];
        const held_path = try r.path(&b, "rows-evaluation.jsonl");
        if (files.exists(held_path)) held.* = try files.Map.open(held_path);
        var hash: Sha256 = .init();
        // The name may change, and what only says how to go on.
        hash.update(r.config.bytes);
        hash.update(text.bytes);
        hash.update(held.bytes);
        const digest = hash.final();
        r.head.fingerprint = std.mem.readInt(u64, digest[0..8], .little);
        if (r.s.form == .decision and r.s.question.type == .choice and !r.s.question.criteria.there()) {
            r.s.question.criteria = decision.Question.found(&r.memory, text.bytes) catch |e| return if (e == error.NotEnoughMemory) error.NotEnoughMemory else r.refuse("The rows give more than 52 different answers. A decision model chooses among 52 options at most");
            if (r.s.question.criteria.there()) r.log("info", "Nobody names options for all rows: they are the answers that the rows give", .{});
        }
        r.learn.read(&r.memory, &r.words, &r.template, text.bytes, how) catch |e| {
            if (e == error.NoRows and r.sights.bad > 0) return r.noPicture("None of the rows can be used. The first picture that cannot be read: {s}, since {s}");
            if (e == error.NoRows and r.learn.filled > 0) return r.refuse("The pictures leave no room for the answers. Choose a longer context, or smaller pictures");
            if (e == error.NoRows and r.learn.blind > 0) return r.refuse("The rows have pictures, and this run is set up for words alone. Choose a model that sees");
            if (e == error.NoRows and r.s.form == .decision) return r.refuse(if (r.learn.long > 0) "The questions are longer than the context. Choose a longer one" else "None of the rows can be used. Each needs a text, a question (or one for all rows in the settings), at least two options, and an answer that is one of them");
            if (e == error.NoRows and r.learn.long > 0) return r.refuse(if (r.s.grpo != null and r.s.grpo.?.prompt > 0) "All prompts are longer than they may be. Choose a longer limit for prompts, a longer context, or shorter answers" else "The prompts leave no room for an answer. Choose a longer context, or shorter answers");
            r.why = r.learn.why;
            return e;
        };
        // In the order in which people will ask.
        if (how.decide) |*d| d.seed = null;
        if (held.bytes.len > 0 and (r.s.evaluate_every > 0 or r.s.draft != null or r.s.form == .decision)) r.held.read(&r.memory, &r.words, &r.template, held.bytes, how) catch |e| switch (e) {
            error.NoRows => r.log("warning", "None of the rows held out can be used", .{}),
            else => return e,
        };
        if (r.learn.blind > 0) return r.refuse("Some of the rows have pictures, and this run is set up for words alone. Choose a model that sees, or other rows");
        if (r.s.pictures) try r.tellSights();
        const token_count: usize = r.words.sizes.len;
        if (token_count > r.loaded.config.shape.vocab) {
            for ([_]*const rows.Rows{ &r.learn, &r.held }) |x| for (x.list) |row| for (row) |t| if (t & 0x7fffffff >= r.loaded.config.shape.vocab) return r.refuse("The tokenizer has words that the model does not know");
        }
        r.log("info", "{d} rows, {d} tokens; {d} rows cut to {d} tokens, {d} left out", .{ r.learn.list.len, r.learn.total, r.learn.cut, r.s.context, r.learn.skipped });
        if (r.s.form == .decision) {
            const all = r.learn.choices[0..r.learn.list.len];
            if (r.learn.long > 0) r.log("warning", "{d} questions are left out: they are longer than {d} tokens", .{ r.learn.long, r.s.context });
            const other = r.learn.skipped - r.learn.long;
            if (other > 0) r.log("warning", "{d} rows are left out: each needs a state, a question, at least two options, and an answer that is one of them", .{other});
            var widest: usize = 0;
            for (all) |*c| widest = @max(widest, c.options);
            r.log("info", "{d} questions with up to {d} options, {s}", .{ all.len, widest, if (r.learn.one_question) "the same in all rows" else "not the same in all rows" });
            if (r.held.list.len == 0) r.log("info", "No rows are held out: nobody knows how often the answers are right, and the probabilities stay as they come", .{});
        } else if (r.learn.long > 0) r.log("warning", "{d} prompts are left out: they are longer than {d} tokens", .{ r.learn.long, how.context });
        if (r.s.form == .pairs) {
            var wrong: usize = 0;
            for (r.learn.list, r.learn.cuts[0..r.learn.list.len]) |row, at| wrong += @intFromBool(at[1] < row.len);
            r.log("info", "{d} questions with their text, {d} of them with a wrong text as well; {d} are compared in a step", .{ r.learn.list.len, wrong, @min(r.s.lines, r.learn.list.len) });
            if (r.learn.list.len < 2) return r.refuse("At least 2 rows are needed: each question learns from the texts of the others");
            if (r.held.list.len > most_pairs_held) r.log("info", "The evaluation takes the first {d} of the rows held out", .{most_pairs_held});
        }
        if (r.s.form == .labelled) {
            const good = std.mem.count(bool, r.learn.good[0..r.learn.list.len], &.{true});
            const bad = r.learn.list.len - good;
            r.log("info", "{d} answers are good and {d} are bad", .{ good, bad });
            if (good == 0 or bad == 0) r.log("warning", "All answers have the same mark: there is little to learn from. KTO needs good and bad ones", .{});
        }
        if (r.s.grpo != null or r.s.draft != null) try r.findEnds();
        if (r.learn.skipped > 0 and r.learn.why.len > 0) r.log("warning", "The model's chat template refused a row: {s}", .{r.learn.why});
    }

    /// How this model takes pictures, for the rows.
    fn looking(r: *Run) Error!rows.Finder {
        r.sights = .{ .memory = &r.memory, .folder = r.s.pictures_in };
        r.sights.limits = sights.Limits.read(r.s.folder, r.s.side) orelse return r.refuse("This model takes the colours of a picture in another way than Qwen3.5 does");
        const pad = r.words.special(picture_pad) orelse return r.refuse("The model's words have no sign for a picture");
        return r.sights.finder(picture_sign, pad);
    }
    /// `f` takes the name of the first picture that cannot be read, and why.
    fn noPicture(r: *Run, comptime f: []const u8) Error {
        r.why = std.fmt.bufPrint(&r.said, f, .{ clip(r.sights.first_bad, 300), r.sights.why }) catch "A picture cannot be read";
        return error.Refused;
    }
    fn tellSights(r: *Run) Error!void {
        const x = &r.sights;
        if (r.learn.most_seen == 0) return if (x.bad > 0) r.noPicture("None of the pictures can be read. The first: {s}, since {s}") else r.refuse("The rows have no pictures that fit into the context. Choose the column with the pictures, a longer context, or a model for words alone");
        if (x.bad > 0) r.log("warning", "{d} pictures cannot be read, and their rows are left out. The first: {s}, since {s}", .{ x.bad, clip(x.first_bad, 300), x.why });
        if (r.learn.filled > 0) r.log("warning", "In {d} rows the first picture does not fit into the context: only the words before it are left", .{r.learn.filled});
        var squares: usize = 0;
        for (x.list[0..x.count]) |*o| squares += o.squares();
        r.log("info", "{d} different pictures; on average one takes {d} tokens, the largest {d}", .{ x.count, squares / 4 / x.count, x.largest / 4 });
        // Other pictures under the same names are another run.
        r.head.fingerprint ^= x.mark.final();
    }
    /// The pictures of a line as the model takes them.
    fn see(r: *Run, line: *const model.Line, room: *const rows.Room) Error!void {
        const n = line.pictures.len;
        if (n == 0) return;
        r.sights.show(&r.loaded.model, room.pictures[0..n], room.which[0..n]) catch |e| {
            if (e == error.NotEnoughMemory) return error.NotEnoughMemory;
            return r.noPicture("A picture that was there at the start cannot be read any more: {s}, since {s}");
        };
    }

    /// The words that end an answer.
    fn findEnds(r: *Run) Error!void {
        if (r.words.eos) |e| {
            r.ends[0] = e;
            r.ends_n = 1;
        }
        if (r.loaded.weights.header != null) return;
        var b: [4096]u8 = undefined;
        var map = files.Map.open(try files.join(&b, r.s.folder, "generation_config.json")) catch return;
        defer map.close();
        const v = Json.parse(map.bytes).get("eos_token_id");
        var it = v.items();
        var one: ?Json = if (v.isArray()) it.next() else v;
        while (one) |x| : (one = if (v.isArray()) it.next() else null) {
            const id = std.math.cast(u32, x.int() orelse continue) orelse continue;
            if (r.ends_n == r.ends.len) return;
            if (std.mem.indexOfScalar(u32, r.ends[0..r.ends_n], id) != null) continue;
            r.ends[r.ends_n] = id;
            r.ends_n += 1;
        }
    }

    // ── The training ────────────────────────────────────────────────────

    fn train(r: *Run, from: ?u64) Error!void {
        const s = &r.s;
        const m = &r.loaded.model;
        const params = m.params;
        const spoken: usize = if (s.grpo) |g| g.longest else 0;
        const longest = @max(r.learn.longest, r.held.longest) + spoken;
        // Rows of the stream in a step.
        const each_step = if (s.grpo) |g| s.lines / g.each else s.lines;
        if (s.prefer != null or s.grpo != null) {
            const a = &s.want.adapter.?;
            // With these the model without its adapter is not the one at the start.
            if (s.want.earlier != null or a.kind == .pissa or a.kind == .loftq) r.reference = .start;
            if (s.prefer) |way| if (!way.looksBack()) {
                r.reference = .none;
            };
        }
        const joined = r.joinedTo(longest);
        // Room for what the model answers, for its drafter.
        const talk: usize = if (s.draft != null) @intCast(@min(s.context, longest + 256)) else 0;
        const most = @max(longest, joined, talk, if (s.grpo) |g| g.each else 0);
        r.most = most;
        m.stop = .{ .context = r, .ask = enough };
        if (s.practise != null) {
            for (m.layers) |*l| {
                var matrices = l.all();
                while (matrices.next()) |x| if (!x.exact and x.in % s.practise.?.group() != 0) return r.refuse("The rows of this model's matrices cannot be cut into the groups of this small format. Choose another one");
            }
            m.practise = s.practise;
            m.follows = s.distill > 0;
        }
        if (s.pictures) m.eyes.?.most = r.sights.largest;
        const why: []const u8 = if (r.only_result) "" else r.toCard(most) catch |e| return if (e == error.Stopped) r.bye() else if (e == error.Refused) error.Refused else r.blame(@errorCast(e));
        if (!r.on_card and !r.only_result) {
            r.loaded.here() catch |e| {
                r.why = r.loaded.why;
                return e;
            };
            try m.prepare(&r.memory, most, s.recompute, true, s.dropout > 0);
            if (s.grpo != null) {
                const a = r.answering(most);
                const whole_need = a.most * m.shape.layers * m.shape.groups * m.shape.head * 2 * @sizeOf(F);
                try m.remember(&r.memory, if (whole_need < (r.memory.limit - r.memory.used) / 4) a.most else a.least);
            }
        }
        if (s.pictures and !r.only_result) {
            if (r.on_card) {
                try m.prepareEyes(&r.memory, true, s.dropout > 0);
                r.cards.look(m);
            }
            try r.sights.begin(m, @max(r.learn.most_squares, r.held.most_squares));
            r.log("info", "The part of the model that sees runs on the processor, and {s}{s}", .{ if (m.eyes.?.learns) "learns" else "stays as it is", if (r.sights.kept) "" else ". There is not enough RAM to keep the pictures, so each is prepared again every time" });
        }
        if (s.form == .decision and s.want.adapter == null) {
            const last = if (m.shape.tied) &m.table else &m.out;
            r.still = last.param;
            r.log("info", "{s} stays as it is: the answers are read with it", .{if (m.shape.tied) "The word table" else "The last matrix, lm_head,"});
        }
        const numbers = try r.memories();
        r.seats = try r.memory.take(Seat, if (r.on_card) r.cards.seats() else 1);
        for (r.seats) |*seat| {
            seat.* = .{ .room = try .init(&r.memory, most), .judge = &r.judge, .decider = &r.decider, .play = &r.play };
            if (s.pictures) try seat.room.sees(&r.memory, @max(r.learn.most_seen, r.held.most_seen));
            if (m.follows) seat.unrounded = try r.memory.take(F, most * m.shape.width);
        }
        const room = &r.seats[0].room;
        if (s.grpo) |g| {
            const all: usize = @max(s.lines, @min(most_held, r.held.list.len));
            r.answers = try .init(&r.memory, all, g.longest, r.answering(most).rows, most);
            r.play = try .init(&r.memory, g, all, most);
            r.asked = try r.memory.take(u32, all);
            r.prompts = try r.memory.take([]const u32, all);
            r.worth = try r.memory.take(f64, all);
            r.tried.list = try r.memory.take([]const u32, all);
            r.tried_tokens = try r.memory.take(u32, all * longest);
            r.tried_order = try r.memory.take(u32, all);
            r.reply = try r.memory.take(u8, rewards.most_text);
            r.log("info", "{d} answers to each prompt, of {d} tokens at most; {d} are written at once at most; the pull to the start is {d}", .{ g.each, g.longest, r.answers.side, g.kl });
        }
        if (s.prefer) |way| {
            r.judge = try .init(&r.memory, way, rows.most_joined, most);
            if (way.measures()) r.other_room = try .init(&r.memory, most);
            for (r.seats[1..], try r.memory.take(prefer.Judge, r.seats.len - 1)) |*seat, *own| {
                own.* = try .init(&r.memory, way, rows.most_joined, most);
                seat.judge = own;
            }
        }
        if (s.grpo) |g| for (r.seats[1..], try r.memory.take(reinforce.Judge, r.seats.len - 1)) |*seat, *own| {
            // What the answers of the step are worth is the same for all.
            own.* = .{ .way = g, .better = r.play.better, .counts = r.play.counts, .before = try r.memory.take(f64, most) };
            seat.play = own;
        };
        if (s.form == .pairs) {
            const all: usize = @intCast(@max(s.lines, @min(most_pairs_held, r.held.list.len)));
            r.match = try .init(&r.memory, r.pool, m.shape.width, s.likeness, all);
            r.texts = try r.memory.take([]const u32, 3 * all);
            r.asked = try r.memory.take(u32, all);
        }
        if (s.form == .decision) {
            const d = &r.decider;
            d.* = try .init(&r.memory, m.shape.width, rows.most_joined);
            for (r.frame.tokens, 0..) |token, i| m.lastRow(token, d.rows[i * m.shape.width ..][0..m.shape.width]);
            d.kept = null;
            if (r.held.list.len > 0) d.kept = try r.memory.take(f32, r.held.list.len * decision.most);
            for (r.seats[1..], try r.memory.take(decision.Head(F), r.seats.len - 1)) |*seat, *own| {
                own.* = try .init(&r.memory, m.shape.width, rows.most_joined);
                own.rows = d.rows;
                seat.decider = own;
            }
        }
        const way_there = try r.course(if (s.grpo != null or s.form == .pairs) 0 else joined, each_step);
        var stream = way_there.stream;
        const total = way_there.total;
        const source = if (s.grpo != null) &r.tried_stream else &stream;
        const looks = r.held.list.len > 0 and (s.evaluate_every > 0 or s.form == .decision);
        var held: ?rows.Stream = if (looks) try rows.Stream.init(&r.memory, &r.held, null, joined, r.held.list.len) else null;
        const evaluate: u64 = if (held != null and s.evaluate_every > 0) @max(1, @as(u64, @intFromFloat(@round(s.evaluate_every * @as(f64, @floatFromInt(total)))))) else 0;
        r.room = room;
        r.held_stream = if (held) |*x| x else null;
        if (s.patience > 0 and evaluate > 0) {
            r.best = try r.memory.take([]F, params.len);
            for (r.best, params) |*x, *p| {
                x.* = try r.memory.take(F, p.w.len);
                @memcpy(x.*, p.w);
            }
        }
        try r.gather();
        if (r.reference == .start and !r.only_result) {
            if (r.on_card) {
                r.cards.push(r.states) catch |e| return r.blame(e);
                r.cards.renew() catch |e| return r.blame(e);
                r.cards.keepStart() catch |e| return r.blame(e);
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
            if (r.only_result) return r.resultOf(step);
            for (0..r.head.step * each_step) |_| _ = stream.next(null);
        }
        if (r.on_card) {
            r.cards.push(r.states) catch |e| return r.blame(e);
            r.cards.renew() catch |e| return r.blame(e);
            if (r.cards.count == 1) r.log("info", "{d} numbers learn, on the {s}, with {d} MB of its memory and {d} MB of RAM", .{ numbers, r.card.name, r.engine.d.used >> 20, r.memory.used >> 20 }) else r.log("info", "{d} numbers learn, on {d} graphics cards ({f}), with {d} MB of RAM", .{ numbers, r.cards.count, r.cards.layout, r.memory.used >> 20 });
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
            if (r.on_card) r.cards.forget() catch |e| return r.blame(e) else for (params) |*p| @memset(p.g, 0);
            var loss: f64 = 0;
            var learned: u64 = 0;
            var tokens: u64 = 0;
            const before = stream.given;
            if (s.prefer != null) r.good_of = r.learn.good;
            for (r.seats) |*seat| {
                if (s.prefer != null) seat.judge.totals = .{};
                if (s.form == .decision) {
                    seat.decider.totals = .{};
                    seat.decider.smoothing = s.smoothing;
                }
            }
            if (s.prefer) |way| if (way.measures()) {
                r.judge.moved = r.movement(&stream, room, s.lines) catch |e| {
                    if (e != error.Stopped) return r.blame(e);
                    stream.given = before;
                    return if (r.wish == .stop) r.bye() else r.finish(saved);
                };
                stream.given = before;
                for (r.seats[1..]) |*seat| seat.judge.moved = r.judge.moved;
            };
            if (s.grpo != null) r.tryOut(&stream, room, step, joined) catch |e| {
                if (e != error.Stopped) return r.blame(e);
                stream.given = before;
                if (r.silent) return r.unjudged(saved);
                return if (r.wish == .stop) r.bye() else r.finish(saved);
            };
            if (s.form == .pairs) {
                tokens = r.liken(&stream, step) catch |e| {
                    if (e != error.Stopped) return r.blame(e);
                    stream.given = before;
                    return if (r.wish == .stop) r.bye() else r.finish(saved);
                };
                loss = r.match.totals.loss;
                learned = r.match.totals.count;
            } else {
                var i: u64 = 0;
                while (i < s.lines) {
                    if (r.look() == .stop) return r.bye();
                    // As many lines as are learned side by side.
                    var n: usize = 0;
                    while (n < r.seats.len and i + n < s.lines) : (n += 1) {
                        const own_room = &r.seats[n].room;
                        r.lines[n] = source.next(own_room) orelse break;
                        try r.see(&r.lines[n], own_room);
                        // Divided at the end, when it is known how many words count.
                        r.hows[n] = .{ .scale = 1, .smoothing = s.smoothing, .dropout = s.dropout, .noise = s.noise, .key = random.keyOf(s.seed, &.{ 0x11e, step, i + n }) };
                    }
                    if (n == 0) break;
                    r.teach(n) catch |e| {
                        if (e != error.Stopped) return r.blame(e);
                        if (r.wish == .stop) return r.bye();
                        // What is saved is the last whole step.
                        stream.given = before;
                        return r.finish(saved);
                    };
                    for (r.lines[0..n], r.losses[0..n]) |*line, x| {
                        loss += x;
                        for (line.targets) |t| learned += @intFromBool(t >= 0);
                        tokens += line.tokens.len;
                    }
                    i += n;
                }
                r.addTotals();
            }
            if (s.form == .decision) loss = r.decider.totals.loss;
            if (s.prefer != null) {
                loss = r.judge.totals.loss;
                learned = r.judge.totals.count;
            }
            if (s.grpo != null) {
                // How much each word counts is already in it.
                loss = r.play.loss;
                learned = 1;
            }
            const speaks = try r.learnFrom(&watch, .{ .loss = loss, .words = learned, .tokens = tokens, .began = began, .total = total, .given = stream.given });
            if (speaks) {
                if (s.prefer != null) try r.metrics(step);
                if (s.form == .pairs) r.tellFound(step, "");
                if (s.form == .decision) r.tellDecided(step, "");
                if (s.grpo) |g| try r.tell(step, each_step * g.each);
            }
            if (r.saver.ready()) try r.settle();
            if (r.look() != .go_on) break;
            if (evaluate > 0 and (step % evaluate == 0 or step == total)) {
                r.phase("evaluating", "");
                const now = (if (s.grpo != null) r.exam(step) else r.evaluation(&held.?, room)) catch |e| {
                    if (e == error.Refused) return error.Refused;
                    if (e != error.Stopped) return r.blame(@errorCast(e));
                    if (r.silent) return r.unjudged(saved);
                    if (r.wish == .stop) return r.bye();
                    break;
                };
                r.say("{{\"type\":\"evaluation\",\"step\":{d},\"loss\":{f}}}", .{ step, Number{ .x = now } });
                try r.events.add("evaluation_loss", step, now);
                if (now < r.head.best) {
                    r.head.best = now;
                    r.head.since_best = 0;
                    if (r.on_card and r.best.len > 0) r.cards.pullWeights() catch |e| return r.blame(e);
                    if (r.best.len > 0) for (r.best, params) |x, *p| @memcpy(x, p.w);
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
    /// Learns the lines of the first `n` seats, side by side.
    fn teach(r: *Run, n: usize) card_model.Error!void {
        const Job = struct {
            r: *Run,
            pub fn run(j: *const @This(), i: usize) card_model.Error!void {
                j.r.losses[i] = try j.r.lesson(i);
            }
        };
        const job: Job = .{ .r = r };
        if (!r.on_card) return job.run(0);
        if (r.inOneGo()) return r.cards.train(r.lines[0..n], r.hows[0..n], r.losses[0..n]);
        return r.cards.learn(r.lines[0..n], &job);
    }
    /// A line is learned in one go, up and down: a pipeline can take several.
    fn inOneGo(r: *const Run) bool {
        const s = &r.s;
        return s.prefer == null and s.grpo == null and s.form != .decision and s.form != .pairs and s.distill == 0;
    }
    fn lesson(r: *Run, i: usize) card_model.Error!f64 {
        const s = &r.s;
        if (s.form == .decision) return r.decide(i);
        if (s.prefer != null) return r.compare(i);
        if (s.grpo != null) return r.follow(i);
        if (s.distill > 0) return r.keepClose(i);
        return r.trainLine(i);
    }
    fn trainLine(r: *Run, i: usize) card_model.Error!f64 {
        return if (r.on_card) r.cards.row(i).train(&r.lines[i], &r.hows[i]) else r.loaded.model.train(&r.lines[i], &r.hows[i]);
    }
    /// What the seats have seen of a step, together at the first.
    fn addTotals(r: *Run) void {
        for (r.seats[1..]) |*seat| {
            if (r.s.prefer != null) inline for (.{ "loss", "count", "reward_good", "reward_bad", "good", "bad", "right" }) |name| {
                @field(r.judge.totals, name) += @field(seat.judge.totals, name);
            };
            if (r.s.form == .decision) inline for (.{ "loss", "count", "right", "sure" }) |name| {
                @field(r.decider.totals, name) += @field(seat.decider.totals, name);
            };
            if (r.s.grpo != null) inline for (.{ "loss", "kl", "words" }) |name| {
                @field(r.play, name) += @field(seat.play, name);
                @field(seat.play, name) = 0;
            };
        }
    }
    /// Copies of the model, which take a line each.
    fn copies(r: *const Run) usize {
        return if (r.on_card) r.cards.layout.copies else 1;
    }
    /// Room for the optimizer's memories; how many numbers learn.
    pub fn memories(r: *Run) Error!usize {
        const params = r.loaded.model.params;
        r.states = try r.memory.take(optimizer.State, params.len);
        var numbers: usize = 0;
        for (r.states, params, 0..) |*x, *p, i| {
            const kind = r.s.kind.of(p.inner());
            if (if (r.on_card) r.cards.stateRoom(i) else null) |at| {
                @memset(at, 0);
                x.* = .over(kind, at, p.w.len);
            } else x.* = try .init(kind, &r.memory, p.w.len);
            numbers += p.w.len;
        }
        if (r.s.kind.turns() and !r.on_card) {
            var largest: usize = 0;
            var side: usize = 0;
            for (params) |*p| if (p.inner()) {
                largest = @max(largest, p.w.len);
                side = @max(side, @min(p.rows, p.cols));
            };
            r.muon = try .init(&r.memory, largest, side);
        }
        r.header = try r.memory.take(u8, 4096 + params.len * 300);
        r.leaves = try r.memory.take(f64, params.len);
        return numbers;
    }
    /// A line holds so many tokens when rows are joined; 0: they are not.
    pub fn joinedTo(r: *const Run, longest: usize) usize {
        const s = &r.s;
        return if (s.packing) @intCast(@max(longest, @min(s.context, if (s.grpo != null) s.lines * longest else r.learn.total))) else 0;
    }
    pub const Course = struct { stream: rows.Stream, total: u64 };
    /// The rows in the order in which they are learned, and the steps they
    /// make.
    pub fn course(r: *Run, joined: usize, each_step: u64) Error!Course {
        const s = &r.s;
        var limit: u64 = std.math.maxInt(u64);
        if (s.epochs) |e| limit = @max(1, @as(u64, @intFromFloat(@ceil(e * @as(f64, @floatFromInt(r.learn.list.len)) - 1e-6))));
        var stream = try rows.Stream.init(&r.memory, &r.learn, s.seed, joined, limit);
        return .{ .stream = stream, .total = if (s.epochs != null) (stream.count() + each_step - 1) / each_step else s.steps };
    }
    /// What the lines of a step came to: the sum of their losses, the words
    /// that count, all tokens; when the step began, how many steps there are,
    /// and how many rows were given so far.
    const Learned = struct { loss: f64, words: u64, tokens: u64, began: u64, total: u64, given: u64 };
    /// The gradients of a step are there: the weights learn from them, and
    /// people hear of it. True when this step is one that is told.
    pub fn learnFrom(r: *Run, watch: *Watch, x: Learned) Error!bool {
        const s = &r.s;
        const params = r.loaded.model.params;
        const step = r.head.step + 1;
        if (r.still) |i| if (r.on_card) r.cards.still(i) catch |e| return r.blame(e) else @memset(params[i].g, 0);
        const one = 1 / @as(f64, @floatFromInt(@max(1, x.words)));
        const loss = x.loss * one;
        var square: f64 = 0;
        if (r.on_card) square = r.cards.square() catch |e| return r.blame(e) else for (params) |*p| {
            square += optimizer.square(r.pool, p.g);
        }
        const length = @sqrt(square) * one;
        switch (watch.look(loss, length)) {
            .fine => {
                const clips = s.max_gradient_value > 0 or s.max_gradient_leaf > 0;
                const left = if (clips) (r.shorten(one) catch |e| return r.blame(e)) else length;
                const cut = if (s.max_gradient > 0 and left > s.max_gradient) s.max_gradient / left else 1;
                for (params, r.states, 0..) |*p, *state, i| {
                    if (r.still) |one_still| if (one_still == i) continue;
                    const rate = switch (p.group) {
                        .usual => s.rate,
                        .second_factor => if (s.plus > 0) s.rate * s.plus else s.rate,
                        .table => if (s.table_rate > 0) s.table_rate else if (s.want.adapter == null) s.rate else s.rate / 10,
                    };
                    const how: optimizer.How = .{ .step = step, .rate = rate * optimizer.rate(s.schedule, step, x.total, s.warmup), .decay = if (p.decay) s.decay else 0, .beta1 = s.beta1, .beta2 = s.beta2, .scale = one * cut * if (clips) r.leaves[i] else 1, .seed = s.seed };
                    if (r.on_card) r.cards.update(i, &how) catch |e| return r.blame(e) else if (state.kind.turns()) state.updateMatrix(&r.muon, r.pool, p.w, p.g, p.rows, p.cols, &how, i) else state.update(r.pool, p.w, p.g, &how, i);
                }
                if (r.on_card) r.cards.renew() catch |e| return r.blame(e) else r.loaded.model.renew();
            },
            .skip => r.log("warning", "Step {d} gave numbers that are none: the weights stay as they were", .{step}),
            .stop => return if (std.math.isFinite(loss) and std.math.isFinite(length)) error.CameApart else error.NoNumber,
        }
        r.head.step = step;
        r.head.tokens += x.tokens;
        r.last_loss = loss;
        const speaks = step % s.log_every == 0 or step == x.total;
        if (speaks) r.say("{{\"type\":\"step\",\"step\":{d},\"epoch\":{d:.4},\"loss\":{f},\"learning_rate\":{f},\"gradient\":{f},\"tokens\":{d},\"ms\":{d}}}", .{
            step,                                                                      @as(f64, @floatFromInt(x.given)) / @as(f64, @floatFromInt(r.learn.list.len)), Number{ .x = loss },
            Number{ .x = s.rate * optimizer.rate(s.schedule, step, x.total, s.warmup) }, Number{ .x = length },                                                             r.head.tokens,
            r.studio.now(r.studio.context) -| x.began,
        });
        if (speaks) {
            try r.events.add("loss", step, loss);
            try r.events.add("learning_rate", step, s.rate * optimizer.rate(s.schedule, step, x.total, s.warmup));
            try r.events.add("gradient", step, length);
        }
        return speaks;
    }
    /// Every number, then every matrix is kept within its limit; `one` is what
    /// the gradients are multiplied with. The length of all that is left.
    fn shorten(r: *Run, one: f64) card_model.Error!f64 {
        const s = &r.s;
        var rest: f64 = 0;
        for (r.loaded.model.params, r.leaves, 0..) |*p, *leaf, i| {
            if (s.max_gradient_value > 0) {
                const top: f32 = @floatCast(@min(std.math.floatMax(f32), s.max_gradient_value / one));
                if (r.on_card) try r.cards.clamp(i, top) else for (p.g) |*x| {
                    x.* = @max(-top, @min(top, x.*));
                }
            }
            const length = @sqrt(if (r.on_card) try r.cards.squareOne(i) else optimizer.square(r.pool, p.g)) * one;
            leaf.* = if (s.max_gradient_leaf > 0 and length > s.max_gradient_leaf) s.max_gradient_leaf / length else 1;
            rest += length * leaf.* * length * leaf.*;
        }
        return @sqrt(rest);
    }
    /// The run goes to the card when there is one that holds it. Otherwise
    /// the text says why not.
    pub fn toCard(r: *Run, most: usize) (card_model.Error || error{Refused})![]const u8 {
        const s = &r.s;
        const m = &r.loaded.model;
        const c = &r.cards;
        if (r.where == .processor) return "as it was told to";
        if (card_model.refusal(&m.shape, most, s.grpo != null or s.draft != null)) |why| return r.stay("{s}", .{why});
        if (try r.openCards()) |why| return why;
        var rooms: [cards.most]u64 = @splat(0);
        try r.roomsOf(&rooms);
        var plan: card_model.Plan = .{ .most = most, .ahead = if (s.prefetch == 0) 4 else @intCast(s.prefetch), .dropout = s.dropout > 0, .vectors = s.form == .pairs or s.form == .decision, .states = s.kind, .keep_start = r.reference == .start, .practise = s.practise, .follows = s.distill > 0 };
        if (s.draft != null) plan.answers = drafter.room(s.draft.?.kind, most);
        if (s.grpo) |g| {
            plan.answers = r.answering(most);
            const a = &plan.answers;
            const place = m.shape.layers * m.shape.groups * (if (m.shape.head <= 64) @as(usize, 64) else 128) * 4;
            const share: usize = @intFromFloat(@as(f64, @floatFromInt(rooms[0])) * g.share);
            a.least = @max(a.least, @min(a.most, share / place));
        }
        if (c.count > 1) {
            if (s.devices == .auto) try r.choose(plan, &rooms) else if (r.unshared(c.layout)) |why| {
                r.closeCards();
                r.why = why;
                return error.Refused;
            }
        }
        if (c.count == 1) {
            if (s.shard_table) r.log("info", "The word table is not shared out: that takes copies in shares on several graphics cards", .{});
            try r.engine.init(&r.memory, m, plan);
        } else try c.share(&r.memory, m, plan, rooms[0..c.count], s.shard_table);
        // What it takes when nothing waits in RAM.
        var whole_run: [cards.most]u64 = @splat(0);
        for (c.engines[0..c.count], rooms[0..c.count], 0..) |e, room, k| {
            if (try r.fitted(e, room, &whole_run[k])) continue;
            const need = e.d.used;
            var b: [60]u8 = undefined;
            const which = if (c.count == 1) "" else std.fmt.bufPrint(&b, " on card {d}", .{k + 1}) catch "";
            r.closeCards();
            r.no_room = true;
            return r.stay("the run needs {d} MB of graphics memory{s} and {d} MB can be had; {s}a shorter context, a lower rank or QLoRA need less", .{ need >> 20, which, room >> 20, if (s.offload == .auto) "" else "more layers in RAM, " });
        }
        for (c.engines[0..c.count], c.cards[0..c.count], rooms[0..c.count], 0..) |e, own, room, k| {
            if (c.count > 1) try own.use();
            const ram = try r.widened(e, own, room, whole_run[k]);
            const there = (if (k == 0) r.device() else own.load(e.d.used)) catch {
                r.no_room = true;
                const why = r.stay("{s}", .{own.trouble()});
                r.closeCards();
                return why;
            };
            try e.fill(there, ram);
            const kept = e.work.len;
            if (kept < e.m.shape.layers) r.log("info", "The work of {d} of {d} layers is stored, that of the others is done twice", .{ kept, e.m.shape.layers });
        }
        r.on_card = true;
        r.gauge = card.Gauge.open(&r.card);
        if (c.count == 1) return "";
        for (c.others[0 .. c.count - 1]) |*o| o.gauge = card.Gauge.open(&o.card);
        const deep = c.layout.pipeline and r.inOneGo() and !s.pictures;
        if (c.layout.pipeline and !deep) r.log("info", "The lines go through the cards one after the other: with these rows a line cannot follow before the one ahead of it is done", .{});
        try c.ready(&r.memory, if (deep) @intCast(@min(2 * c.layout.layers, (s.lines + c.layout.copies - 1) / c.layout.copies)) else 1);
        try r.card.use();
        r.tellCards();
        return "";
    }
    fn closeCards(r: *Run) void {
        r.cards.close();
        r.card.close();
    }
    /// Opens the cards that were chosen, and says how they share the work.
    /// Otherwise the text says why there are none.
    fn openCards(r: *Run) error{Refused}!?[]const u8 {
        const s = &r.s;
        const c = &r.cards;
        c.alone(&r.engine, &r.card);
        var list = s.chosen;
        var n = s.chosen_count;
        const named = n > 0;
        if (!named) {
            n = @min(list.len, card.Card.number());
            for (list[0..n], 0..) |*x, i| x.* = .{ .index = i };
        }
        // Without any, the one that is opened says why.
        if (n == 0) list[0] = .{ .index = 0 };
        n = @max(1, n);
        // The first that can be used does it alone.
        const alone = s.devices == .one or r.loaded.model.crew != null;
        if (n > 1 and s.devices != .one and alone) r.log("info", "Several runs at once share one graphics card: the others are not used", .{});
        if (!alone and s.devices == .custom and n > 1 and s.layout.count() != n) {
            if (named or s.layout.count() > n) {
                r.why = std.fmt.bufPrint(&r.said, "The layout {f} takes {d} graphics cards, and there are {d}. Its numbers multiplied must be the number of cards, for example {s} for 4 cards", .{ s.layout, s.layout.count(), n, cards.Layout.example }) catch unreachable;
                return error.Refused;
            }
            n = s.layout.count();
        }
        if (n == 1 and s.devices != .auto and s.devices != .one and r.loaded.model.crew == null) r.log("info", "There is one graphics card, so nothing is shared out", .{});
        const skips = s.devices == .auto or alone;
        const many = n > 1 and !alone;
        var b: [500]u8 = undefined;
        var why: []const u8 = "";
        var there: usize = 0;
        for (list[0..n]) |which| {
            if (alone and there == 1) break;
            const own = if (there == 0) &r.card else &c.others[there - 1].card;
            if (there == 0 and own.context != null) {
                if (own.is(which)) {
                    // What the run before left is of use to one card alone.
                    if (many and own.memory != 0) own.give();
                    if (many) r.was = 0;
                    own.may(which);
                    there = 1;
                    continue;
                }
                own.close();
                r.was = 0;
            }
            own.openAt(which) catch |e| {
                why = switch (e) {
                    error.NoDriver, error.NoCard => "there is no NVIDIA card with its driver",
                    error.TooOld => "the NVIDIA card is older than the RTX 30 series",
                    // The next card may take its place.
                    else => std.fmt.bufPrint(&b, "{s}", .{clip(own.trouble(), b.len)}) catch unreachable,
                };
                if (skips) {
                    if (named and n > 1) r.log("warning", "One of the chosen graphics cards is not used: {s}", .{why});
                    continue;
                }
                if (many) {
                    r.why = std.fmt.bufPrint(&r.said, "Card {d} of those that were chosen cannot be used: {s}", .{ there + 1, why }) catch unreachable;
                    r.closeCards();
                    return error.Refused;
                }
                const text = r.stay("{s}", .{why});
                r.closeCards();
                return try text;
            };
            there += 1;
        }
        if (there == 0) return try r.stay("{s}", .{why});
        if (there > 1) c.begin(&r.engine, &r.card, switch (s.devices) {
            .auto => .of(.copies, there),
            .one => unreachable,
            .custom => s.layout,
            inline .layers, .copies, .sharded, .pipeline => |x| .of(@field(cards.Layout.Mode, @tagName(x)), there),
        });
        return null;
    }
    /// The memory that this run can have on each card.
    fn roomsOf(r: *Run, rooms: *[cards.most]u64) card_model.Error!void {
        const c = &r.cards;
        for (c.cards[0..c.count], rooms[0..c.count]) |own, *room| {
            if (c.count > 1) try own.use();
            // One that is named twice is shared.
            var same: u64 = 0;
            for (c.cards[0..c.count]) |x| same += @intFromBool(x.place == own.place);
            room.* = ((own.free() catch 0) + own.memory_bytes -| card_reserve) / same;
            if (r.s.budget > 0) room.* = @min(room.*, r.s.budget);
            if (own.budget > 0) room.* = @min(room.*, own.budget);
        }
        if (c.count > 1) try r.card.use();
    }
    /// Why the work of this run cannot be shared out so, or null.
    fn unshared(r: *const Run, layout: cards.Layout) ?[]const u8 {
        const s = &r.s;
        const m = &r.loaded.model;
        if (layout.layers > m.shape.layers) return "The model has fewer layers than there are graphics cards for them";
        if (s.pictures and layout.copies > 1) return "The part of the model that sees works on one line at a time, on the processor. With pictures the cards can share the layers, but not have copies";
        if (s.lines < layout.copies) return "Each copy of the model needs a line of its own: rows at once times batches must be at least the number of copies";
        if (!s.shard_table) return null;
        if (!layout.sharded or layout.copies < 2) return "The rows of the word table can only be shared out between copies in shares. Choose copies in shares, or leave the table whole";
        if (layout.layers > 1) return "The rows of the word table can only be shared out when each copy has all its layers on one card. Leave out layers in the layout, or leave the table whole";
        if (m.table != .param or s.want.adapter != null) return "The rows of the word table can only be shared out when the whole model learns. Choose the method Full, or leave the table whole";
        return null;
    }
    /// Copies are the fastest, where each card holds the whole run. Otherwise
    /// one card, when it does, and the layers shared out when it does not.
    fn choose(r: *Run, plan: card_model.Plan, rooms: *[cards.most]u64) card_model.Error!void {
        const c = &r.cards;
        try r.engine.init(&r.memory, &r.loaded.model, plan);
        const need = r.engine.d.used;
        r.s.shard_table = false;
        if (r.unshared(c.layout) == null) {
            for (rooms[0..c.count]) |room| {
                if (need > room) break;
            } else return;
        }
        const layers = cards.Layout.of(.layers, c.count);
        if (need > rooms[0] and r.unshared(layers) == null) {
            c.layout = layers;
            return;
        }
        r.log("info", "One of {d} graphics cards does the work: it holds the whole run, and not each of the others does, or a step has too few lines for them", .{c.count});
        c.close();
        try r.card.use();
        try r.roomsOf(rooms);
    }
    /// After `init`: what must wait in RAM does. False when the card is too
    /// small even so. `all`: the bytes without layers in RAM.
    fn fitted(r: *Run, e: *card_model.Engine, room: u64, all: *u64) card_model.Error!bool {
        const s = &r.s;
        if (s.states_away == .yes or (s.states_away == .short and e.d.used > room)) {
            try e.putStatesAway();
            r.log("info", "The optimizer's memories wait in RAM ({d} MB)", .{e.state_bytes >> 20});
        }
        all.* = e.d.used;
        if (s.recompute == .ram and e.d.used > room) try e.putInputsAway();
        // The first of all layers.
        if (s.offload == .count) try e.putAway(@intCast(@min(s.offload_layers -| e.plan.before, e.m.shape.layers)));
        return e.d.used <= room or (s.offload == .auto and try e.fit(room));
    }
    /// Uses what is still free, and takes the RAM for what waits there.
    fn widened(r: *Run, e: *card_model.Engine, own: *card.Card, room: u64, whole_run: u64) card_model.Error![]u8 {
        const s = &r.s;
        const layers = e.m.shape.layers;
        // Recomputing makes the run fit; what is free is still used, as it is
        // faster and gives the same numbers.
        const spare = if (s.recompute == .off) room else room -| card_spare;
        try e.keepMore(spare);
        if (s.recompute == .ram and e.work.len < layers and !e.plan.inputs_away) {
            try e.putInputsAway();
            try e.keepMore(spare);
        }
        if (s.prefetch == 0) e.ahead = 1;
        const bytes = e.ramBytes();
        if (bytes == 0) return &.{};
        // Memory that copies fast cannot be moved out, so not all is taken.
        if (r.memory.used + bytes > r.memory.limit) return error.NotEnoughMemory;
        var ram: []u8 = undefined;
        if (own.pin(bytes)) |x| {
            ram = x;
            r.memory.limit -= bytes;
        } else ram = try r.memory.take(u8, bytes);
        if (e.plan.away > 0) r.log("info", "{d} of {d} layers wait in RAM ({d} MB): all of them would need {d} MB of graphics memory, and {d} MB can be had", .{ e.plan.away, layers, (e.plan.away * e.layer_bytes) >> 20, whole_run >> 20, room >> 20 });
        if (e.plan.inputs_away) r.log("info", "The inputs of the layers wait in RAM for the way back", .{});
        return ram;
    }
    /// Which card has what.
    fn tellCards(r: *Run) void {
        const c = &r.cards;
        var b: [4000]u8 = undefined;
        var w: std.Io.Writer = .fixed(&b);
        for (c.engines[0..c.count], c.cards[0..c.count], 0..) |e, own, k| w.print("{s}{{\"index\":{d},\"card\":{d},\"name\":\"{f}\",\"bytes\":{d},\"copy\":{d},\"first\":{d},\"layers\":{d}}}", .{ if (k == 0) "" else ",", k, own.place, Escaped{ .text = own.name }, e.d.used, k / c.layout.layers, e.plan.before, e.m.shape.layers }) catch return;
        const l = &c.layout;
        const mode: []const u8 = if (l.copies > 1 and l.layers > 1) "custom" else if (l.sharded) "sharded" else if (l.copies > 1) "copies" else if (l.pipeline) "pipeline" else "layers";
        r.say("{{\"type\":\"cards\",\"mode\":\"{s}\",\"layout\":\"{f}\",\"table_rows\":{},\"list\":[{s}]}}", .{ mode, l.*, c.cut, w.buffered() });
        r.log("info", "{d} graphics cards share the work: {f}{s}", .{ c.count, l.*, if (c.cut) ", with the rows of the word table shared out" else "" });
    }
    /// What the engine has to remember of answers.
    fn answering(r: *const Run, most: usize) @FieldType(card_model.Plan, "answers") {
        const g = &r.s.grpo.?;
        const held: usize = @min(most_held, r.held.list.len);
        const lines: usize = @intCast(r.s.lines);
        const prompt = @max(r.learn.longest, r.held.longest);
        const least = prompt + g.each * g.longest;
        return .{ .rows = @max(g.each, @min(most, @max(lines, held))), .longest = prompt + g.longest, .least = least, .most = @max(least, lines / g.each * prompt + lines * g.longest, held * (prompt + g.longest)) };
    }
    fn evaluation(r: *Run, held: *rows.Stream, room: *const rows.Room) (card_model.Error || Error)!f64 {
        held.given = 0;
        if (r.s.form == .pairs) {
            const n: usize = @min(most_pairs_held, r.held.list.len);
            for (r.asked[0..n], 0..) |*o, i| o.* = @intCast(i);
            const all = r.gatherTexts(&r.held, n);
            try r.pass(all, null, false);
            r.match.totals = .{};
            r.match.weigh(n, all, false);
            r.tellFound(r.head.step, ", rows held out");
            return r.match.totals.loss / @as(f64, @floatFromInt(@max(1, n)));
        }
        if (r.s.form == .decision) {
            const mean = try r.heldDecided(held, room);
            r.tellDecided(r.head.step, ", rows held out");
            return mean;
        }
        r.good_of = r.held.good;
        const way = r.s.prefer orelse {
            const mean = try r.heldLoss(held);
            if (r.s.practise != null) {
                r.setPlainly(true);
                defer r.setPlainly(false);
                r.measured("Loss without rounding", r.head.step, try r.heldLoss(held));
            }
            return mean;
        };
        const j = &r.judge;
        j.totals = .{};
        if (way.measures()) {
            j.moved = try r.movement(held, room, std.math.maxInt(u64));
            held.given = 0;
        }
        while (held.next(room)) |line| {
            try r.lookBack(0, &line, room);
            const n = try r.wordLosses(0, &line, .own, j.losses);
            prefer.Judge.weigh(j, &line, j.losses[0..n], j.losses[0..n]);
        }
        return j.totals.loss / @as(f64, @floatFromInt(@max(1, j.totals.count)));
    }

    fn heldLoss(r: *Run, held: *rows.Stream) (card_model.Error || Error)!f64 {
        const Job = struct {
            r: *Run,
            pub fn run(j: *const @This(), i: usize) card_model.Error!void {
                const o = j.r;
                o.losses[i] = try if (o.on_card) o.cards.row(i).loss(&o.lines[i]) else o.loaded.model.loss(&o.lines[i]);
            }
        };
        const job: Job = .{ .r = r };
        held.given = 0;
        var loss: f64 = 0;
        var learned: u64 = 0;
        while (true) {
            var n: usize = 0;
            while (n < r.copies()) : (n += 1) {
                r.lines[n] = held.next(&r.seats[n].room) orelse break;
                try r.see(&r.lines[n], &r.seats[n].room);
            }
            if (n == 0) break;
            if (r.on_card) try r.cards.sideBySide(n, &job) else try job.run(0);
            for (r.lines[0..n], r.losses[0..n]) |*line, x| {
                loss += x;
                for (line.targets) |t| learned += @intFromBool(t >= 0);
            }
        }
        return loss / @as(f64, @floatFromInt(@max(1, learned)));
    }

    // ── Practising a small format ───────────────────────────────────────

    fn setPlainly(r: *Run, plainly: bool) void {
        if (!r.on_card) {
            r.loaded.model.plainly = plainly;
            return;
        }
        for (0..r.cards.layout.copies) |i| r.cards.row(i).setPlainly(plainly);
    }
    /// Learns a line, and to say what the model says without rounding.
    fn keepClose(r: *Run, i: usize) card_model.Error!f64 {
        const out = r.seats[i].unrounded;
        const line = &r.lines[i];
        if (r.on_card) {
            const own = r.cards.row(i);
            own.setPlainly(true);
            defer own.setPlainly(false);
            try own.vectors(line, null, out);
        } else {
            r.setPlainly(true);
            defer r.setPlainly(false);
            try r.loaded.model.vectors(line, null, out);
        }
        r.hows[i].follow = .{ .share = r.s.distill, .vectors = out };
        return r.trainLine(i);
    }

    // ── Questions and their texts ───────────────────────────────────────

    /// The texts of the first `n` rows in `asked`: questions, what belongs to
    /// them, wrong ones. How many there are.
    fn gatherTexts(r: *Run, from: *const rows.Rows, n: usize) usize {
        var all = 2 * n;
        for (r.asked[0..n], 0..) |which, i| {
            const row = from.list[which];
            const at = from.cuts[which];
            r.texts[i] = row[0..at[0]];
            r.texts[n + i] = row[at[0]..at[1]];
            if (at[1] == row.len) continue;
            r.texts[all] = row[at[1]..];
            all += 1;
        }
        for (r.match.keys[0..all], r.texts[0..all]) |*k, text| k.* = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(text));
        return all;
    }
    /// The vectors of the first `all` texts, with the dropout of `step` when
    /// there is one; or, with `back`, what the pulls on them teach.
    fn pass(r: *Run, all: usize, step: ?u64, back: bool) card_model.Error!void {
        const Job = struct {
            r: *Run,
            learns: bool,
            back: bool,
            pub fn run(j: *const @This(), i: usize) card_model.Error!void {
                const o = j.r;
                const w = o.match.width;
                const m = &o.loaded.model;
                const line = &o.lines[i];
                const how = &o.hows[i];
                const learn = if (j.learns) how else null;
                const from = o.spans[i][0] * w;
                const end = o.spans[i][1] * w;
                if (j.back) {
                    const pulls = o.match.pulls[from..end];
                    return if (o.on_card) o.cards.row(i).trainVectors(line, how, pulls) else m.trainVectors(line, how, pulls);
                }
                const out = o.match.vectors[from..end];
                return if (o.on_card) o.cards.row(i).vectors(line, learn, out) else m.vectors(line, learn, out);
            }
        };
        const s = &r.s;
        const job: Job = .{ .r = r, .learns = step != null, .back = back };
        var texts: pairs.Lines = .{ .texts = r.texts[0..all], .joined = if (s.packing) r.most else 0 };
        while (true) {
            var n: usize = 0;
            while (n < r.copies()) : (n += 1) {
                const begins = texts.at;
                r.lines[n] = texts.next(&r.seats[n].room) orelse break;
                r.spans[n] = .{ begins, texts.at };
                r.hows[n] = .{ .scale = 1, .dropout = s.dropout, .noise = s.noise, .key = random.keyOf(s.seed, &.{ 0x11e, step orelse 0, begins }) };
            }
            if (n == 0) return;
            try if (!r.on_card) job.run(0) else if (back) r.cards.learn(r.lines[0..n], &job) else r.cards.sideBySide(n, &job);
        }
    }
    /// All rows of a step are compared with each other, however few of them
    /// the card takes at a time. The number of tokens.
    fn liken(r: *Run, stream: *rows.Stream, step: u64) card_model.Error!u64 {
        var n: usize = 0;
        while (n < r.s.lines) : (n += 1) r.asked[n] = stream.nextRow() orelse break;
        const all = r.gatherTexts(&r.learn, n);
        try r.pass(all, step, false);
        r.match.totals = .{};
        r.match.weigh(n, all, true);
        try r.pass(all, step, true);
        var tokens: u64 = 0;
        for (r.texts[0..all]) |text| tokens += text.len;
        return tokens;
    }
    fn tellFound(r: *Run, step: u64, comptime where: []const u8) void {
        const t = &r.match.totals;
        const one = 1 / @as(f64, @floatFromInt(@max(1, t.count)));
        r.measured("Own text found first" ++ where, step, @as(f64, @floatFromInt(t.first)) * one);
        r.measured("Mean reciprocal rank" ++ where, step, t.place * one);
        r.measured("Similarity to the own text" ++ where, step, t.near * one);
    }

    // ── Questions with options ──────────────────────────────────────────

    fn decide(r: *Run, i: usize) card_model.Error!f64 {
        const d = r.seats[i].decider;
        const line = &r.lines[i];
        d.which = r.seats[i].room.rows[0..line.segments.len];
        d.choices = r.learn.choices;
        const kept = d.kept;
        d.kept = null;
        defer d.kept = kept;
        const by = d.reader();
        try if (r.on_card) r.cards.row(i).trainRead(line, &r.hows[i], &by) else r.loaded.model.trainRead(line, &r.hows[i], &by);
        // Its totals hold the loss.
        return 0;
    }
    fn heldDecided(r: *Run, held: *rows.Stream, room: *const rows.Room) card_model.Error!f64 {
        const d = &r.decider;
        d.totals = .{};
        d.smoothing = 0;
        d.choices = r.held.choices;
        held.given = 0;
        while (held.next(room)) |line| {
            d.which = room.rows[0..line.segments.len];
            try if (r.on_card) r.cards.row(0).vectors(&line, null, d.vectors) else r.loaded.model.vectors(&line, null, d.vectors);
            d.weigh(line.segments.len, false);
        }
        return d.totals.loss / @as(f64, @floatFromInt(@max(1, d.totals.count)));
    }
    fn tellDecided(r: *Run, step: u64, comptime where: []const u8) void {
        const t = &r.decider.totals;
        const one = 1 / @as(f64, @floatFromInt(@max(1, t.count)));
        r.measured("Right answers" ++ where, step, @as(f64, @floatFromInt(t.right)) * one);
        r.measured("Probability of the right answer" ++ where, step, t.sure * one);
    }
    /// The files that make the result a decision model. The rows held out are
    /// answered once more, by what is saved.
    fn decisionFiles(r: *Run, f: *files.Folder) Error!void {
        const d = &r.decider;
        var found: [3]?f64 = @splat(null);
        d.totals = .{};
        if (r.held_stream) |held| r.lastLook(held, &found) catch |e| {
            if (e != error.Stopped) return r.blame(e);
            d.totals = .{};
            r.log("info", "The run was ended before the rows held out were answered again: the probabilities stay as they come", .{});
        };
        var types: std.EnumSet(decision.Type) = .empty;
        for (r.learn.choices[0..r.learn.list.len]) |*c| types.insert(c.type);
        var w: std.Io.Writer = .fixed(&r.text);
        r.frame.write(&w) catch return error.PathTooLong;
        try f.inner(decision.templates);
        try f.file(decision.template_file, w.buffered());
        w = .fixed(&r.text);
        r.decisionNote(&w, &found, types) catch {
            // The question may be too long to stand in the note.
            w = .fixed(&r.text);
            r.learn.one_question = false;
            r.decisionNote(&w, &found, types) catch return error.PathTooLong;
        };
        try f.file(decision.note, w.buffered());
    }
    fn lastLook(r: *Run, held: *rows.Stream, found: *[3]?f64) card_model.Error!void {
        // The best weights may be others than the last.
        if (r.best.len > 0) if (r.on_card) {
            try r.cards.push(r.states);
            try r.cards.renew();
        } else r.loaded.model.renew();
        const mean = try r.heldDecided(held, r.room);
        const t = &r.decider.totals;
        const all = r.held.choices[0..r.held.list.len];
        for (found, 0..) |*x, i| x.* = decision.temperature(@enumFromInt(i), all, r.decider.kept.?);
        r.log("info", "Of {d} rows held out {d} are answered right, with a loss of {d:.3}", .{ t.count, t.right, mean });
        if (t.count < decision.least_rows) r.log("info", "They are too few to make the probabilities true: that takes {d} of a type", .{decision.least_rows});
    }
    fn decisionNote(r: *Run, w: *std.Io.Writer, found: *const [3]?f64, types: std.EnumSet(decision.Type)) std.Io.Writer.Error!void {
        try w.print("{{\"decision\":1,\"type\":\"openjev\",\"options\":{d},\"temperature\":{{", .{decision.most});
        for (found, 0..) |x, i| try w.print("{s}\"{t}\":{d:.4}", .{ if (i == 0) "" else ",", @as(decision.Type, @enumFromInt(i)), x orelse 1 });
        try w.writeAll("},\"types\":[");
        var it = types.iterator();
        var first = true;
        while (it.next()) |x| try listed(w, &first, @tagName(x));
        try w.writeAll("],\"question\":");
        if (r.learn.one_question) try r.learn.question.write(w) else try w.writeAll("null");
        const t = &r.decider.totals;
        try w.writeAll(",\"checked\":");
        if (t.count == 0) try w.writeAll("null}\n") else try w.print("{{\"rows\":{d},\"right\":{d:.4}}}}}\n", .{ t.count, @as(f64, @floatFromInt(t.right)) / @as(f64, @floatFromInt(t.count)) });
    }

    // ── Preferences ─────────────────────────────────────────────────────

    /// The losses of the line's words, from copy `i`; how many there are.
    fn wordLosses(r: *Run, i: usize, line: *const model.Line, with: model.With, out: []f64) card_model.Error!usize {
        var n: usize = 0;
        for (line.targets) |t| n += @intFromBool(t >= 0);
        const to = out[0..n];
        if (r.on_card) {
            const own = r.cards.row(i);
            own.setWith(with);
            defer own.setWith(.own);
            _ = try own.loss(line);
            for (to, own.losses()[0..n]) |*o, x| o.* = x;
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
    fn lookBack(r: *Run, i: usize, line: *const model.Line, room: *const rows.Room) card_model.Error!void {
        const j = r.seats[i].judge;
        if (j.way.method == .kto) for (j.good[0..line.segments.len], room.rows[0..line.segments.len]) |*g, row| {
            g.* = r.good_of[row];
        };
        if (!j.way.looksBack()) return;
        const n = try r.wordLosses(i, line, r.reference, j.losses);
        prefer.Judge.sums(line, j.losses[0..n], j.before, null);
    }
    fn compare(r: *Run, i: usize) card_model.Error!f64 {
        const seat = &r.seats[i];
        const how = &r.hows[i];
        try r.lookBack(i, &r.lines[i], &seat.room);
        how.judge = seat.judge.learns();
        how.smoothing = 0;
        return r.trainLine(i);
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
                    const n = try r.wordLosses(0, &other, with, j.losses);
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
        const twos = j.way.method != .kto;
        for ([_]struct { []const u8, f64 }{
            .{ "Reward of good answers", of(t.reward_good, t.good) },
            .{ "Reward of bad answers", of(t.reward_bad, t.bad) },
            .{ if (twos) "Good answer preferred" else "Moved on other answers", if (twos) of(@floatFromInt(t.right), t.count) else j.moved },
        }) |x| {
            if (!std.math.isFinite(x[1]) or ((!twos and j.way.kto != .kto) and x[0][0] == 'M')) continue;
            r.say("{{\"type\":\"metric\",\"name\":\"{s}\",\"step\":{d},\"value\":{f}}}", .{ x[0], step, Number{ .x = x[1] } });
            try r.events.add(x[0], step, x[1]);
        }
    }

    // ── Rewards ──────────────────────────────────────────────────────────

    /// Answers to the first `n` of `prompts`, `each` to one, which are rows of
    /// `from`, and what they are worth.
    fn sample(r: *Run, from: *const rows.Rows, n: usize, each: usize, key: u64) card_model.Error!void {
        const g = &r.s.grpo.?;
        for (r.prompts[0..n], r.asked[0..n]) |*p, row| p.* = from.list[row];
        const ask: @import("answers.sig").Ask = .{ .prompts = r.prompts[0..n], .each = each, .sharp = 1 / g.temperature, .key = key, .words = @min(r.words.sizes.len, r.loaded.model.shape.vocab), .ends = r.ends[0..r.ends_n] };
        if (r.on_card) try r.answers.write(&r.cards.row(0), &ask) else try r.answers.write(&r.loaded.model, &ask);
        const worth = r.worth[0 .. n * each];
        @memset(worth, 0);
        r.by_rule = @splat(0);
        for (g.rules, r.by_rule[0..g.rules.len]) |*rule, *total| {
            if (rule.kind == .judge) {
                try r.askJudge(rule, from, each, worth, total);
                continue;
            }
            for (worth, 0..) |*w, i| {
                const x = rule.worth(g.from, r.saidIn(from, i), from.right[r.asked[i / each]]) orelse blk: {
                    r.warnOnce("A pattern took too long for an answer, which gets nothing for it", .{});
                    break :blk 0;
                };
                w.* += rule.weight * x;
                total.* += x;
            }
        }
    }
    /// The text of an answer; it stays until the next.
    fn saidIn(r: *Run, from: *const rows.Rows, i: usize) []const u8 {
        const before: []const u8 = if (from.opened) "<think>\n" else "";
        @memcpy(r.reply[0..before.len], before);
        return r.reply[0 .. before.len + r.words.read(r.answers.of(i), r.reply[before.len..]).len];
    }
    fn warnOnce(r: *Run, comptime f: []const u8, args: anytype) void {
        if (r.warned) return;
        r.warned = true;
        r.log("warning", f, args);
    }
    /// The studio asks a model for its opinion on each answer.
    fn askJudge(r: *Run, rule: *const rewards.Rule, from: *const rows.Rows, each: usize, worth: []f64, total: *f64) card_model.Error!void {
        const some = 12000;
        var first: usize = 0;
        while (first < worth.len) : (first += most_judged) {
            const part = worth[first..@min(worth.len, first + most_judged)];
            const id = r.judged;
            r.judged += part.len;
            for (0..part.len) |k| {
                const row = r.asked[(first + k) / each];
                r.say("{{\"type\":\"judge\",\"id\":{d},\"wants\":\"{f}\",\"question\":\"{f}\",\"right\":\"{f}\",\"answer\":\"{f}\"}}", .{ id + k, Escaped{ .text = clip(rule.text, 2000) }, Escaped{ .text = clip(from.asked[row], some) }, Escaped{ .text = clip(from.right[row], some) }, Escaped{ .text = clip(r.saidIn(from, first + k), some) } });
            }
            for (part, 0..) |*w, k| {
                const x = run_parts.hear(&r.studio, id + k, judge_ms, r, enough) catch |e| {
                    r.silent = e == error.Silent;
                    return error.Stopped;
                };
                if (!std.math.isFinite(x)) {
                    r.warnOnce("The judge gave no number for an answer, which gets nothing for it", .{});
                    continue;
                }
                const fair = std.math.clamp(x, 0, 1);
                w.* += rule.weight * fair;
                total.* += fair;
            }
        }
    }
    /// The judge is gone. Without it the run would learn something else than
    /// was asked, or nothing: it ends, and can go on from its checkpoint.
    fn unjudged(r: *Run, saved: ?u64) Error!void {
        const step = r.head.step;
        if (step == 0) return r.refuse("The judge has not answered for 5 minutes, so the answers cannot be rewarded. Start its model, then begin again");
        try r.settle();
        if (saved != step) try r.save(false);
        r.why = std.fmt.bufPrint(&r.said, "The judge has not answered for 5 minutes, so the answers cannot be rewarded. Step {d} is saved: start the judge's model, then go on from there", .{step}) catch unreachable;
        return error.Refused;
    }
    /// The answers of a step, and the lines to learn from them.
    fn tryOut(r: *Run, stream: *rows.Stream, room: *const rows.Room, step: u64, joined: usize) card_model.Error!void {
        const g = &r.s.grpo.?;
        var n: usize = 0;
        while (n < r.s.lines / g.each) : (n += 1) {
            if (stream.next(room) == null) break;
            r.asked[n] = room.rows[0];
        }
        try r.sample(&r.learn, n, g.each, random.keyOf(r.s.seed, &.{ 0xa95e, step }));
        const all = n * g.each;
        r.play.begin(r.worth[0..all], r.answers.counts[0..all], @intCast(r.s.lines / r.s.accumulation));
        var at: usize = 0;
        for (r.tried.list[0..all], 0..) |*row, i| {
            const prompt = r.prompts[i / g.each];
            const answer = r.answers.of(i);
            const to = r.tried_tokens[at..][0 .. prompt.len + answer.len];
            @memcpy(to[0..prompt.len], prompt);
            for (to[prompt.len..], answer) |*o, t| o.* = t | rows.learned;
            row.* = to;
            at += to.len;
        }
        r.tried_stream = .{ .rows = &r.tried, .order = r.tried_order[0..all], .seed = null, .joined = joined, .limit = all };
        // An answer now and then, for people.
        if (all > 0 and (std.math.isPowerOfTwo(step) or step % 50 == 0)) r.log("info", "To \"{s}\" it said \"{s}\", worth {d:.2}", .{ clip(r.learn.asked[r.asked[0]], 200), clip(r.saidIn(&r.learn, 0), 500), r.worth[0] });
    }
    fn follow(r: *Run, i: usize) card_model.Error!f64 {
        const seat = &r.seats[i];
        const j = seat.play;
        const line = &r.lines[i];
        _ = try r.wordLosses(i, line, r.reference, j.before);
        j.rows = seat.room.rows[0..line.segments.len];
        r.hows[i].judge = j.learns();
        r.hows[i].smoothing = 0;
        return r.trainLine(i);
    }
    /// The rows held out are answered once each; the better, the lower.
    fn exam(r: *Run, step: u64) card_model.Error!f64 {
        const n: usize = @min(most_held, r.held.list.len);
        for (r.asked[0..n], 0..) |*o, i| o.* = @intCast(i);
        try r.sample(&r.held, n, 1, random.keyOf(r.s.seed, &.{0xe8a3}));
        var mean: f64 = 0;
        for (r.worth[0..n]) |x| mean += x / @as(f64, @floatFromInt(n));
        r.measured("Reward on rows held out", step, mean);
        return -mean;
    }
    pub fn measured(r: *Run, name: []const u8, step: u64, value: f64) void {
        r.say("{{\"type\":\"metric\",\"name\":\"{s}\",\"step\":{d},\"value\":{f}}}", .{ name, step, Number{ .x = value } });
        // A curve less is no reason to end the run.
        r.events.add(name, step, value) catch {};
    }
    fn tell(r: *Run, step: u64, lines: u64) Error!void {
        const g = &r.s.grpo.?;
        // The last step of an epoch may have fewer.
        const all: usize = @intCast(@min(lines, r.tried_stream.limit));
        const one = 1 / @as(f64, @floatFromInt(@max(1, all)));
        var worth: f64 = 0;
        var length: f64 = 0;
        for (r.worth[0..all], r.answers.counts[0..all]) |x, n| {
            worth += x * one;
            length += @as(f64, @floatFromInt(n)) * one;
        }
        r.measured("Reward", step, worth);
        r.measured("Length of the answers", step, length);
        r.measured("KL", step, r.play.kl / @as(f64, @floatFromInt(@max(1, r.play.words))));
        if (g.rules.len == 1) return;
        for (g.rules, 0..) |*rule, i| {
            var before: usize = 0;
            for (g.rules[0..i]) |*x| before += @intFromBool(x.kind == rule.kind);
            var b: [60]u8 = undefined;
            const name = if (before == 0) rule.kind.name() else std.fmt.bufPrint(&b, "{s} {d}", .{ rule.kind.name(), before + 1 }) catch unreachable;
            r.measured(name, step, r.by_rule[i] * one);
        }
    }

    // ── To the disk ─────────────────────────────────────────────────────

    /// The weights of a checkpoint as they were then, not the best before it.
    fn resultOf(r: *Run, step: u64) Error!void {
        var name: [40]u8 = undefined;
        r.place = std.fmt.bufPrint(&name, "result-{d}", .{step}) catch unreachable;
        defer r.place = "result";
        // Its drafter is trained after the last step.
        r.s.draft = null;
        r.phase("saving", "Writing the result");
        try r.result();
        r.say("{{\"type\":\"done\",\"stopped\":false,\"result\":\"{s}\"}}", .{r.place});
    }
    pub fn result(r: *Run) Error!void {
        const params = r.loaded.model.params;
        const list = try r.memory.take(files.Tensor, params.len);
        const adapter = r.s.want.adapter;
        var need: u64 = 32 << 20;
        for (list, params) |*t, *p| {
            const flat = p.rows == 1 and !std.mem.endsWith(u8, p.name, "lora_A.weight") and !std.mem.endsWith(u8, p.name, "lora_B.weight");
            t.* = .{ .name = p.name, .kind = if (adapter == null) .BF16 else .F32, .shape = if (flat) .{ p.cols, 0 } else .{ p.rows, p.cols }, .numbers = p.w, .stack = p.stack, .less = if (p.less) 1 else 0 };
            if (t.shape[1] == 0) t.dims = 1;
            need += t.size();
        }
        // Beside what was learned stands the start, to be taken away from the
        // model as it is.
        for (r.loaded.model.layers) |*l| {
            var matrices = l.all();
            while (matrices.next()) |x| if (x.start) |low| {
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
        }
        var b: [4096]u8 = undefined;
        var f: files.Folder = .{};
        try f.begin(try r.path(&b, r.place), need);
        errdefer f.drop();
        try files.writeTensors(&f, if (adapter == null) "model.safetensors" else "adapter_model.safetensors", list, r.header);
        for ([_][]const u8{ "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "chat_template.jinja", "generation_config.json", "config.json", "preprocessor_config.json", "processor_config.json" }) |name| {
            if (adapter != null and (std.mem.eql(u8, name, "config.json") or std.mem.eql(u8, name, "generation_config.json"))) continue;
            if (!r.s.pictures and std.mem.indexOf(u8, name, "processor") != null) continue;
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
        // Wherever the folder goes, its export knows the type to take.
        if (r.s.practise) |q| {
            var w: std.Io.Writer = .fixed(&r.text);
            w.print("{{\"practised\":\"{s}\"}}\n", .{q.label()}) catch return error.PathTooLong;
            try f.file(practice_note, w.buffered());
        }
        if (r.s.form == .decision) try r.decisionFiles(&f);
        if (r.s.form == .pairs) {
            // How sentence-transformers makes vectors with it.
            try f.file("modules.json",
                \\[{"idx":0,"name":"0","path":"","type":"sentence_transformers.models.Transformer"},
                \\{"idx":1,"name":"1","path":"1_Pooling","type":"sentence_transformers.models.Pooling"},
                \\{"idx":2,"name":"2","path":"2_Normalize","type":"sentence_transformers.models.Normalize"}]
            );
            try f.inner(files.pooling);
            var w: std.Io.Writer = .fixed(&r.text);
            w.print("{{\"word_embedding_dimension\":{d},\"pooling_mode_cls_token\":false,\"pooling_mode_mean_tokens\":false,\"pooling_mode_max_tokens\":false,\"pooling_mode_mean_sqrt_len_tokens\":false,\"pooling_mode_weightedmean_tokens\":false,\"pooling_mode_lasttoken\":true,\"include_prompt\":true}}", .{r.loaded.model.shape.width}) catch return error.PathTooLong;
            try f.file(files.pooling ++ "/config.json", w.buffered());
            w = .fixed(&r.text);
            w.print("{{\"prompts\":{{\"query\":\"{f}\",\"document\":\"{f}\"}},\"default_prompt_name\":null,\"similarity_fn_name\":\"cosine\"}}", .{ Escaped{ .text = r.s.heads[0] }, Escaped{ .text = r.s.heads[1] } }) catch return error.PathTooLong;
            try f.file("config_sentence_transformers.json", w.buffered());
        }
        try f.finish();
        if (r.s.draft == null) return;
        if (r.wish != .go_on) return r.log("info", "The run was ended early: no drafter is trained", .{});
        // The model itself is there already; without a drafter it is slower.
        drafter.run(r) catch |e| if (e == error.Stopped) r.log("info", "The training of the drafter was ended early: there is none", .{}) else r.log("warning", "The drafter could not be trained ({s}). The model itself is finished and saved", .{drafter.why(e)});
    }
    fn listed(w: *std.Io.Writer, first: *bool, name: []const u8) std.Io.Writer.Error!void {
        try w.print("{s}\"{s}\"", .{ if (first.*) "" else ",", name });
        first.* = false;
    }
    fn adapterConfig(r: *Run, w: *std.Io.Writer, a: *const load.Adapter) std.Io.Writer.Error!void {
        // The start takes as many ranks again; the strength stays.
        const twice: usize = if ((a.kind == .pissa or a.kind == .loftq)) 2 else 1;
        try w.print("{{\"peft_type\":\"LORA\",\"task_type\":\"{s}\",\"base_model_name_or_path\":\"{f}\",\"r\":{d},\"lora_alpha\":{d},\"lora_dropout\":{d},\"use_rslora\":{},\"use_dora\":{},\"bias\":\"none\",\"fan_in_fan_out\":false,\"inference_mode\":true,\"target_modules\":[", .{ if (r.s.form == .pairs) "FEATURE_EXTRACTION" else "CAUSAL_LM", Escaped{ .text = r.s.folder }, a.rank * twice, a.alpha * @as(f64, @floatFromInt(twice)), r.s.dropout, a.root, a.kind == .dora });
        // Those that this model has.
        var first = true;
        const layers = r.loaded.model.layers;
        const joined = r.loaded.config.kind == .phi3;
        for (std.enums.values(model.Module), 0..) |x, i| {
            const any = for (layers) |*l| {
                if (l.linear[i].a != model.no_param) break true;
            } else false;
            // Matrices that the file keeps as one have one name.
            const name: []const u8 = if (!joined) @tagName(x) else switch (x) {
                .q_proj => "qkv_proj",
                .gate_proj => "gate_up_proj",
                .k_proj, .v_proj, .up_proj => continue,
                else => @tagName(x),
            };
            if (any) try listed(w, &first, name);
        }
        const names = r.loaded.config.kind.expertNames();
        var learns: [3]bool = @splat(false);
        for (layers) |*l| for (l.experts) |*e| for (&learns, &e.linear) |*o, *x| {
            o.* = o.* or x.a != model.no_param;
        };
        for (learns, names) |any, name| if (any) try listed(w, &first, name);
        if (a.parts.count() > 0) {
            var it = a.parts.iterator();
            while (it.next()) |x| try listed(w, &first, @tagName(x));
            // Others with the same names, which did not learn.
            try w.writeAll("],\"exclude_modules\":[\"patch_embed.proj\",\"merger.linear_fc1\",\"merger.linear_fc2\"");
        }
        try w.writeAll("]");
        const own = a.ofExperts();
        if (own != a.rank and (learns[0] or learns[1] or learns[2])) {
            // Of the same strength as the others.
            const part = @as(f64, @floatFromInt(own)) / @as(f64, @floatFromInt(a.rank));
            const alpha = a.alpha * if (a.root) @sqrt(part) else part;
            for ([_][]const u8{ "rank_pattern", "alpha_pattern" }, [_]f64{ @floatFromInt(own), alpha }) |key, value| {
                try w.print(",\"{s}\":{{", .{key});
                var one = true;
                for (learns, names) |any, name| if (any) {
                    try w.print("{s}\"{s}\":{d}", .{ if (one) "" else ",", name, value * @as(f64, @floatFromInt(twice)) });
                    one = false;
                };
                try w.writeAll("}");
            }
        }
        const tied = r.loaded.config.shape.tied;
        const table = a.table or (tied and a.out);
        const out = a.out and !tied;
        try w.print(",\"modules_to_save\":{s}}}", .{if (table and out) "[\"embed_tokens\",\"lm_head\"]" else if (table) "[\"embed_tokens\"]" else if (out) "[\"lm_head\"]" else "null"});
    }
};
