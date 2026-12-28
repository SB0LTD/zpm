//! One run that teaches VoxCPM2 a voice, from its folder to its result: as
//! speech_run.sig's for Chatterbox, with the same lines, settings, checkpoints
//! and way to go on. Three of the model's networks learn at once, each with an
//! adapter of its own (speech_flow.sig); on the card they share one block of
//! memory, and layers of the largest one may wait in RAM.
//!
//! `Coder` turns recordings into latents and back, and texts into tokens:
//! tools/train_flow_coder.sig's, or a small one for the tests.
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
const flow = @import("speech_flow.sig");
const flow_prepare = @import("speech_flow_prepare.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const run_parts = @import("run_parts.sig");
const speech_prepare = @import("speech_prepare.sig");
const speech_run = @import("speech_run.sig");
const speech_sample = @import("speech_sample.sig");
const Order = @import("picture_rows.sig").Order;
const Events = @import("events.sig").Events;
const Saver = @import("saver.sig").Saver;
const Watch = @import("watch.sig").Watch;
const Error = run_parts.Error;
const Escaped = run_parts.Escaped;
const Number = run_parts.Number;
const Engine = card_model.Engine;
const clip = run_parts.clip;

/// What the network is called in the files of an adapter.
pub const family = "voxcpm2";
const adapter_file = "adapter_model.safetensors";
/// The files that a coder reads.
pub const Files = struct {
    model: []const u8 = "",
    config: []const u8 = "",
    letters: []const u8 = "",
    /// audiovae.pth
    sound: []const u8 = "",
};
const card_spare = 768 << 20;
/// The network that makes sound out of latents, when samples are spoken.
const sample_spare = 700 << 20;
/// Frames of a sample at most: 19 seconds.
pub const sample_frames = 120;

/// Does the run in this folder ask for VoxCPM2? It is one on speech.
pub fn isWanted(folder: []const u8) bool {
    if (!speech_run.isWanted(folder)) return false;
    var b: [4096]u8 = undefined;
    var map = files.Map.open(files.join(&b, folder, "config.json") catch return false) catch return false;
    defer map.close();
    const all = Json.parse(map.bytes);
    if (all.get("speech").get("family").there()) return all.get("speech").get("family").is(family);
    var room: [4096]u8 = undefined;
    const base = if (all.get("model").get("base").there()) all.get("model").get("base") else all.get("model").get("id");
    const home = homeOf(base.text(&room) catch return false);
    var c: [4096]u8 = undefined;
    if (files.exists(files.join(&c, home, "audiovae.pth") catch return false)) return true;
    // An adapter of an earlier run says it.
    var about = files.Map.open(files.join(&c, home, "about.json") catch return false) catch return false;
    defer about.close();
    return Json.parse(about.bytes).get("family").is(family);
}
fn homeOf(id: []const u8) []const u8 {
    return if (std.ascii.endsWithIgnoreCase(id, ".safetensors")) std.fs.path.dirname(id) orelse "." else id;
}

/// The three networks on the card. To the rest of a run they are one engine
/// with one list of parameters.
const Trio = struct {
    /// base, residual, painter
    each: [3]Engine = undefined,
    plan: struct { away: usize = 0 } = .{},
    slot_count: usize = 0,
    ahead: usize = 0,

    fn used(t: *const Trio) u64 {
        var sum: u64 = 0;
        for (&t.each) |*e| sum += e.d.used;
        return sum;
    }
    const Where = struct { e: *Engine, i: usize };
    fn of(t: *Trio, param: usize) Where {
        var i = param;
        for (&t.each) |*e| {
            if (i < e.m.params.len) return .{ .e = e, .i = i };
            i -= e.m.params.len;
        }
        unreachable;
    }
    fn list(t: *Trio) flow.Three(Engine) {
        t.each[0].ahead = t.ahead;
        return .{ .base = &t.each[0], .residual = &t.each[1], .painter = &t.each[2] };
    }
    fn stateRoom(t: *Trio, param: usize) []u8 {
        const x = t.of(param);
        return x.e.stateRoom(x.i);
    }
    fn push(t: *Trio, states: []const optimizer.State) card_model.Error!void {
        var at: usize = 0;
        for (&t.each) |*e| {
            try e.push(states[at..][0..e.m.params.len]);
            try e.renew();
            at += e.m.params.len;
        }
    }
    pub fn pull(t: *Trio, states: []const optimizer.State) card_model.Error!void {
        var at: usize = 0;
        for (&t.each) |*e| {
            try e.pull(states[at..][0..e.m.params.len]);
            at += e.m.params.len;
        }
    }
    fn pullWeights(t: *Trio) card_model.Error!void {
        for (&t.each) |*e| try e.pullWeights();
    }
    fn forget(t: *Trio) card_model.Error!void {
        for (&t.each) |*e| try e.forget();
    }
    fn square(t: *Trio) card_model.Error!f64 {
        var sum: f64 = 0;
        for (&t.each) |*e| sum += try e.square();
        return sum;
    }
    /// `how.seed` tells the parameters of the networks apart.
    fn update(t: *Trio, param: usize, how: *const optimizer.How) card_model.Error!void {
        const x = t.of(param);
        try x.e.update(x.i, how);
    }
};

pub fn Run(comptime Coder: type) type {
    return struct {
        const Self = @This();
        studio: run_parts.Studio,
        memory: Memory = .{},
        pool: *Pool,
        folder: []const u8,
        where: run_parts.Where = .best,
        s: speech_run.Settings = .{},
        files: Files = .{},
        /// For people, when something went wrong.
        why: []const u8 = "",
        text: [64 << 10]u8 = undefined,
        reason: [600]u8 = undefined,
        said: [900]u8 = undefined,
        config: files.Map = .{},
        rows_file: files.Map = .{},
        coder: Coder = undefined,
        rows: speech_prepare.Rows = .{},
        prepared: flow_prepare.Prepared = .{},
        told: u64 = 0,
        weights: files.Map = .{},
        infos: [1024]safetensors.TensorInfo = undefined,
        n: flow.Network = undefined,
        /// Of the three networks, one behind the other.
        params: []model.Param(f32) = &.{},
        bench: flow.Bench = undefined,
        // Of a recording and of the voice before it.
        sound: []f32 = &.{},
        heard: []f32 = &.{},
        voice: []f32 = &.{},
        sample_letters: []const u32 = &.{},
        sample_file: []u8 = &.{},
        sample_sound: []f32 = &.{},
        sampled: ?u64 = null,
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
        engine: Trio = .{},
        which: card.Card.Which = .{ .index = 0 },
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
        const stay = Common.stay;
        const blame = Common.blame;
        const gather = Common.gather;
        const save = Common.save;
        const settle = Common.settle;
        const finish = Common.finish;
        const Own = speech_run.Reading(Self);
        const keep = Own.keep;
        const find = Own.find;
        const training = Own.training;
        const recordings = Own.recordings;
        const keepSample = speech_sample.Parts(Self).keepSample;
        const silent = speech_sample.Parts(Self).silent;
        pub fn paramList(r: *const Self) []model.Param(f32) {
            return r.params;
        }
        pub fn layerCount(r: *const Self) usize {
            return r.n.layerCount();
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
            r.phase("loading_model", "Reading the weights");
            try r.open();
            r.phase("loading_data", "Reading the rows");
            if (!try r.data()) return r.bye();
            if (r.look() != .go_on) return r.bye();
            r.phase("preparing", "Making room for the training");
            try r.train(from);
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
            if (given.get("adapter").yes(false)) {
                const home = homeOf(id);
                s.adapter = if (home.len != id.len) id else try r.find(.{}, .{}, id, &.{adapter_file}, "The adapter's folder holds no " ++ adapter_file);
                var about: files.Map = .{};
                defer about.close();
                var before: Json = .{};
                const at = try files.join(&b, home, "about.json");
                if (files.exists(at)) {
                    about = try files.Map.open(at);
                    before = Json.parse(about.bytes);
                }
                if (before.get("family").there() and !before.get("family").is(family)) return r.refuse("This adapter was taught to another speech model: choose the model it belongs to");
                const base = if (given.get("base").there()) given.get("base") else before.get("base");
                if (!base.there()) return r.refuse("This adapter does not tell which model it belongs to: choose the model as well");
                id = try r.keep(base, "The model's folder");
                if (!files.exists(id)) {
                    r.why = std.fmt.bufPrint(&r.said, "The adapter belongs to the model {s}, which is not on this computer at that place", .{clip(id, 500)}) catch "The adapter's model is not on this computer";
                    return error.Refused;
                }
            }
            const home = homeOf(id);
            const f = &r.files;
            f.model = if (home.len != id.len) id else try r.find(.{}, .{}, home, &.{"model.safetensors"}, "The model's folder holds no model.safetensors");
            f.config = try r.find(.{}, .{}, home, &.{"config.json"}, "The file config.json is missing beside the model");
            f.letters = try r.find(.{}, .{}, home, &.{"tokenizer.json"}, "The file tokenizer.json is missing beside the model");
            f.sound = try r.find(.{}, .{}, home, &.{"audiovae.pth"}, "The file audiovae.pth is missing beside the model");
            try r.training(all);
            try r.recordings(all);
        }
        /// The networks and their new adapters.
        fn open(r: *Self) Error!void {
            const s = &r.s;
            var factors: [128]f64 = undefined;
            var count: usize = 0;
            {
                gen.weights.file_name = "config.json";
                var config = try files.Map.open(r.files.config);
                defer config.close();
                var list = Json.parse(config.bytes).get("lm_config").get("rope_scaling").get("short_factor").items();
                while (list.next()) |x| {
                    const by = x.float() orelse 0;
                    if (count == factors.len or !(by > 0.1 and by < 1000)) return r.trouble(gen.weights.wrong("a factor", .{}));
                    factors[count] = by;
                    count += 1;
                }
                if (count == 0) return r.trouble(gen.weights.wrong("no short_factor", .{}));
            }
            gen.weights.file_name = std.fs.path.basename(r.files.model);
            r.weights = try files.Map.open(r.files.model);
            const file = safetensors.Index.parse(r.weights.bytes, &r.infos) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
            r.n.fill(&r.memory, r.pool, &file, factors[0..count]) catch |e| return r.trouble(e);
            if (s.adapter.len == 0) {
                r.n.adapters(&r.memory, s.rank, random.keyOf(s.seed, &.{51}), s.where.feed_forward) catch |e| return r.trouble(e);
            } else try r.goOn();
            for (r.n.three()) |m| {
                m.scale = @floatCast(s.alpha / @as(f64, @floatFromInt(s.rank)));
                m.stop = .{ .context = r, .ask = enough };
            }
            r.n.ear.stop = .{ .context = r, .ask = enough };
            var all: usize = 0;
            for (r.n.three()) |m| all += m.params.len;
            r.params = try r.memory.take(model.Param(f32), all);
            var at: usize = 0;
            // (the numbers themselves are the networks')
            for (r.n.three()) |m| {
                @memcpy(r.params[at..][0..m.params.len], m.params);
                at += m.params.len;
            }
        }
        /// With an adapter of an earlier run, as it is.
        fn goOn(r: *Self) Error!void {
            const s = &r.s;
            gen.weights.file_name = "The adapter";
            var map = try files.Map.open(s.adapter);
            defer map.close();
            if (safetensors.SafetensorsFile.init(map.bytes.ptr, map.bytes.len)) |x| {
                const own = Json.parse(x.headerJson()).get("__metadata__").get("sbai_model");
                if (own.there() and !own.is(family)) return r.refuse("This adapter was taught to another speech model: choose the model it belongs to");
            }
            const index = safetensors.Index.parse(map.bytes, try r.memory.take(safetensors.TensorInfo, 1024)) catch |e| return r.trouble(gen.weights.wrong("the header: {t}", .{e}));
            r.n.finished(&r.memory, &index) catch |e| return r.trouble(e);
            s.rank = r.n.rank;
            s.alpha = @floatFromInt(s.rank);
            var b: [4096]u8 = undefined;
            const beside = try files.join(&b, homeOf(s.adapter), "adapter_config.json");
            if (files.exists(beside)) {
                var config = try files.Map.open(beside);
                defer config.close();
                const told = Json.parse(config.bytes);
                s.alpha = told.get("lora_alpha").float() orelse s.alpha;
                if (told.get("use_rslora").yes(false)) s.alpha *= @sqrt(@as(f64, @floatFromInt(s.rank)));
            }
            if (!(s.alpha > 0)) return r.refuse("The adapter's strength in adapter_config.json is none");
            r.log("info", "It goes on with the adapter as it is: rank {d}. The settings for new adapters are not used, except dropout and LoRA+", .{s.rank});
        }
        /// Rows, recordings and texts. False: the run was stopped.
        fn data(r: *Self) Error!bool {
            const s = &r.s;
            var b: [4096]u8 = undefined;
            r.rows_file = try files.Map.open(try r.path(&b, "rows.jsonl"));
            r.rows.read(&r.memory, r.rows_file.bytes, s.folder) catch |e| return if (e == error.NoRows) r.refuse("None of the rows names a recording") else error.NotEnoughMemory;
            if (r.rows.skipped > 0) r.log("warning", "{d} rows name no recording and are left out", .{r.rows.skipped});
            const p = &r.prepared;
            r.coder.open(r.pool, &r.files, r.where == .processor) catch |e| return r.trouble(e);
            {
                defer r.coder.close();
                p.make(&r.memory, &r.n, &r.coder, &r.rows, &s.how, .{ .context = r, .step = preparing }) catch |e| {
                    if (e == error.Stopped) return false;
                    return r.trouble(e);
                };
                if (s.sample_text.len > 0) {
                    const said: []const u32 = r.coder.letters(s.sample_text, s.how.language, try r.memory.take(u32, flow.most_letters)) catch |e| return r.unspoken(e);
                    if (said.len > speech_sample.most_text) return r.unspoken(error.LongText);
                    for (said) |x| if (x >= r.n.known) return r.unspoken(error.NotText);
                    r.sample_letters = said;
                }
            }
            const f = &p.found;
            r.log("info", "{d} recordings to learn from, {d} held out: {d} minutes of {d} speakers; {d} of them had to be listened to", .{ p.learned, p.list.len - p.learned, (f.numbers + flow.per_minute / 2) / flow.per_minute, r.rows.speakers, f.made });
            if (f.bad > 0) r.log("warning", "{d} rows cannot be used. The first is {s}: {s}", .{ f.bad, clip(f.first_bad, 500), f.why });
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

        // ── The training ────────────────────────────────────────────────────

        fn train(r: *Self, from: ?u64) Error!void {
            const s = &r.s;
            const p = &r.prepared;
            const params = r.params;
            const wide = r.n.wide;
            const start = r.sample_letters.len + 1;
            const speaks = r.sample_letters.len > 0;
            const most = @max(p.most, if (speaks) start else 0);
            const frames = @max(2, p.frames);
            r.bench = try .init(&r.n, &r.memory, most, frames);
            r.sound = try r.memory.take(f32, p.frames * flow.frame);
            r.heard = try r.memory.take(f32, p.frames * wide);
            r.voice = try r.memory.take(f32, flow_prepare.most_voice * wide);
            if (speaks) r.sample_sound = try r.memory.take(f32, sample_frames * flow.frame);
            const why = r.toCard(most, frames) catch |e| return if (e == error.Stopped) r.bye() else if (e == error.Refused) error.Refused else r.blame(@errorCast(e));
            if (!r.on_card) {
                for (r.n.three(), [_]usize{ most, most, flow.seen * frames }) |m, tokens| try m.prepare(&r.memory, tokens, .on, true, s.dropout > 0);
                if (speaks) for ([_]*model.Model(f32){ &r.n.base, &r.n.residual }) |m| try m.remember(&r.memory, start + sample_frames);
                if (wide >= 1024) r.log("warning", "The processor does the work ({s}): a step takes a minute or more", .{why});
            }
            r.states = try r.memory.take(optimizer.State, params.len);
            var count: usize = 0;
            for (r.states, params, 0..) |*x, *q, i| {
                if (r.on_card and r.engine.of(i).e.plan.states_away) {
                    const at = r.engine.stateRoom(i);
                    @memset(at, 0);
                    x.* = .over(s.kind, at, q.w.len);
                } else x.* = try .init(s.kind, &r.memory, q.w.len);
                count += q.w.len;
            }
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
                r.log("info", "{d} numbers learn, on the {s}, with {d} MB of its memory and {d} MB of RAM", .{ count, r.card.name, r.engine.used() >> 20, r.memory.used >> 20 });
            } else {
                for (r.n.three()) |m| m.renew();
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
                for (which) |i| words += p.list[i].frames;
                const one = 1 / @as(f64, @floatFromInt(words));
                var sum: flow.Loss = .{};
                var seen: u64 = 0;
                for (which, 0..) |i, k| {
                    if (r.look() == .stop) return r.bye();
                    const item = try r.itemOf(i, random.keyOf(s.seed, &.{ 52, step, k }));
                    const how: model.Learn = .{ .scale = 1, .dropout = s.dropout, .key = random.keyOf(s.seed, &.{ 53, step, k }) };
                    const got = r.pass(&item, random.keyOf(s.seed, &.{ 55, step, k }), &how) catch |e| {
                        if (e != error.Stopped) return r.blame(e);
                        // What is saved is the last whole step.
                        return if (r.wish == .stop) r.bye() else r.finish(saved);
                    };
                    sum.flow += got.flow;
                    sum.stop += got.stop;
                    seen += r.bench.all + 1;
                }
                const loss = sum.sum() * one;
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
                        if (!r.on_card) for (r.n.three()) |m| m.renew();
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
                    try r.events.add("loss_direction", step, sum.flow * one);
                    try r.events.add("loss_end", step, sum.stop * one);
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
        fn hosts(r: *Self) flow.Three(model.Model(f32)) {
            return .{ .base = &r.n.base, .residual = &r.n.residual, .painter = &r.n.painter };
        }
        fn pass(r: *Self, item: *const flow.Item, key: u64, how: ?*const model.Learn) flow.PassError!flow.Loss {
            return if (r.on_card) r.bench.pass(r.engine.list(), item, key, how) else r.bench.pass(r.hosts(), item, key, how);
        }
        /// Recording `i`, half of the time with another one before it.
        fn itemOf(r: *Self, i: usize, key: u64) Error!flow.Item {
            const p = &r.prepared;
            const one = &p.list[i];
            const wide = r.n.wide;
            const heard = r.heard[0 .. one.frames * wide];
            _ = try p.read(i, r.sound, heard);
            var voice: []const f32 = &.{};
            if (p.voiceFor(i, key)) |other| voice = r.voice[0 .. try p.read(other, &.{}, r.voice) * wide];
            return .{ .letters = one.letters, .sound = r.sound[0 .. one.frames * flow.frame], .heard = heard, .voice = voice };
        }
        /// The loss of the recordings held out, for a frame; each always with
        /// the same noise.
        fn evaluation(r: *Self) Error!f64 {
            const p = &r.prepared;
            var sum: f64 = 0;
            var words: u64 = 0;
            for (p.learned..p.list.len) |i| {
                const item = try r.itemOf(i, random.keyOf(r.s.seed, &.{ 54, i }));
                const got = r.pass(&item, random.keyOf(r.s.seed, &.{ 56, i }), null) catch |e| return r.blame(e);
                sum += got.sum();
                words += got.frames;
            }
            return sum / @as(f64, @floatFromInt(words));
        }
        /// Speaks the person's text: the voice is in the adapters.
        fn sample(r: *Self) Error!void {
            if (r.sample_letters.len == 0 or r.sampled == r.head.step) return;
            r.sampled = r.head.step;
            const began = r.studio.now(r.studio.context);
            r.phase("evaluating", "Speaking a sample");
            const ask: flow.Ask = .{ .letters = r.sample_letters, .seed = r.s.seed };
            // About two frames for a token, as the model's own program ends it.
            const most: usize = @min(sample_frames, 6 * r.sample_letters.len + 10);
            const out = r.sample_sound[0 .. most * flow.frame];
            const got = (if (r.on_card) flow.speak(&r.bench, r.engine.list(), &ask, out) else flow.speak(&r.bench, r.hosts(), &ask, out)) catch |e| {
                if (e == error.Stopped) return;
                return r.blame(e);
            };
            r.coder.open(r.pool, &r.files, r.where == .processor) catch |e| return r.silent(e);
            defer r.coder.close();
            const sound: []const f32 = r.coder.speak(got) catch |e| return r.silent(e);
            try r.keepSample(sound, Coder.rate, began);
        }
        /// The run goes to the card when there is one that holds it. Otherwise
        /// the text says why not.
        fn toCard(r: *Self, most: usize, frames: usize) (card_model.Error || error{Refused})![]const u8 {
            const s = &r.s;
            if (r.where == .processor) return "as it was told to";
            const three = r.n.three();
            for (three) |m| if (card_model.refusal(&m.shape, most, false)) |why| return r.stay("{s}", .{why});
            r.card.openAt(r.which) catch |e| return r.stay("{s}", .{switch (e) {
                error.NoDriver, error.NoCard => "there is no NVIDIA card with its driver",
                error.TooOld => "the NVIDIA card is older than the RTX 30 series",
                else => r.card.trouble(),
            }});
            var room = (r.card.free() catch 0) -| run_parts.card_reserve;
            if (s.budget > 0) room = @min(room, s.budget);
            const t = &r.engine;
            const places = if (r.sample_letters.len == 0) 0 else r.sample_letters.len + 1 + sample_frames;
            t.ahead = if (s.prefetch == 0) 4 else @intCast(s.prefetch);
            for (&t.each, three, [_]usize{ most, most, flow.seen * frames }, 0..) |*e, m, tokens, i| {
                try e.init(&r.memory, m, .{ .most = tokens, .ahead = t.ahead, .dropout = s.dropout > 0, .vectors = true, .states = s.kind, .answers = if (places == 0 or i == 2) .{} else .{ .rows = 1, .longest = places, .least = places, .most = places } });
            }
            const base = &t.each[0];
            const others = t.each[1].d.used + t.each[2].d.used;
            // Only one of them has things in RAM, as they share the places
            // through which these come and go.
            if (s.states_away == .yes or (s.states_away == .short and t.used() > room)) {
                try base.putStatesAway();
                r.log("info", "The optimizer's memories of the largest network wait in RAM ({d} MB)", .{base.state_bytes >> 20});
            }
            const whole_run = t.used();
            const m = three[0];
            if (s.offload == .count) try base.putAway(@intCast(@min(s.offload_layers, m.shape.layers)));
            if (t.used() > room and (s.offload != .auto or others >= room or !try base.fit(room - others))) {
                const need = t.used();
                r.card.close();
                return r.stay("the run needs {d} MB of graphics memory and {d} MB can be had; {s}shorter recordings or a lower rank need less", .{ need >> 20, room >> 20, if (s.offload == .auto) "" else "more layers in RAM, " });
            }
            // What is free keeps the work of layers, which is faster: first
            // that of the painter, which has the most tokens.
            const spare = room -| card_spare -| @as(u64, if (places > 0) sample_spare else 0);
            for ([_]usize{ 2, 1, 0 }) |i| {
                const e = &t.each[i];
                const rest = t.used() - e.d.used;
                try e.keepMore(spare -| rest);
            }
            if (s.prefetch == 0) t.ahead = 1;
            t.slot_count = base.slot_count;
            t.plan.away = base.plan.away;
            const bytes = base.ramBytes();
            var ram: []u8 = &.{};
            if (bytes > 0) {
                if (r.memory.used + bytes > r.memory.limit) return error.NotEnoughMemory;
                if (r.card.pin(bytes)) |x| {
                    ram = x;
                    r.memory.limit -= bytes;
                } else ram = try r.memory.take(u8, bytes);
                if (base.plan.away > 0) r.log("info", "{d} of {d} layers wait in RAM ({d} MB): all of them would need {d} MB of graphics memory, and {d} MB can be had", .{ base.plan.away, r.layerCount(), (base.plan.away * base.layer_bytes) >> 20, whole_run >> 20, room >> 20 });
            }
            const device = r.card.load(t.used()) catch {
                const why = r.stay("{s}", .{r.card.trouble()});
                r.card.close();
                return why;
            };
            var from = device.base;
            for (&t.each, 0..) |*e, i| {
                const size = e.d.used;
                try e.fill(.{ .kind = device.kind, .base = from, .size = size }, if (i == 0) ram else &.{});
                from += size;
            }
            r.on_card = true;
            r.gauge = card.Gauge.open(&r.card);
            return "";
        }

        // ── To the disk ─────────────────────────────────────────────────────

        /// The adapter as PEFT writes one, and what it was made with. The run
        /// ends with this.
        pub fn result(r: *Self) Error!void {
            const s = &r.s;
            const list = try r.memory.take(files.Tensor, r.params.len);
            var need: u64 = 1 << 20;
            for (list, r.params) |*t, *q| {
                t.* = .{ .name = q.name, .shape = .{ q.rows, q.cols }, .numbers = q.w };
                need += t.size();
            }
            var b: [4096]u8 = undefined;
            var f: files.Folder = .{};
            try f.begin(try r.path(&b, "result"), need);
            errdefer f.drop();
            try files.writeTensorsOf(&f, adapter_file, list, family, try r.memory.take(u8, 4096 + list.len * 200));
            const base = Escaped{ .text = r.files.model };
            const forward = for (r.n.three()) |m| {
                if (m.layers[0].linear[@backingInt(model.Module.down_proj)].a != model.no_param) break true;
            } else false;
            const names = if (forward) "\"q_proj\",\"k_proj\",\"v_proj\",\"o_proj\",\"gate_proj\",\"up_proj\",\"down_proj\"" else "\"q_proj\",\"k_proj\",\"v_proj\",\"o_proj\"";
            try f.file("adapter_config.json", std.fmt.bufPrint(&r.text, "{{\"peft_type\":\"LORA\",\"task_type\":null,\"base_model_name_or_path\":\"{f}\",\"r\":{d},\"lora_alpha\":{d},\"lora_dropout\":{d},\"use_rslora\":false,\"use_dora\":false,\"bias\":\"none\",\"fan_in_fan_out\":false,\"inference_mode\":true,\"target_modules\":[{s}],\"modules_to_save\":null}}", .{ base, s.rank, s.alpha, s.dropout, names }) catch return error.PathTooLong);
            try f.file("about.json", std.fmt.bufPrint(&r.text, "{{\"kind\":\"speech-lora\",\"family\":\"{s}\",\"base\":\"{f}\",\"language\":\"{f}\",\"recordings\":{d},\"rank\":{d},\"alpha\":{d},\"steps\":{d}}}", .{ family, base, Escaped{ .text = s.how.language }, r.prepared.learned, s.rank, s.alpha, r.head.step }) catch return error.PathTooLong);
            try f.finish();
        }
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

/// Hears in a file of any kind: one frame out of each byte.
const Tiny = struct {
    mark: u64 = 1,
    pub const rate = 48_000;
    var sound: [sample_frames]f32 = undefined;

    fn open(c: *Tiny, _: *Pool, _: *const Files, _: bool) error{Stopped}!void {
        c.* = .{};
    }
    fn close(_: *Tiny) void {}
    pub fn letters(_: *Tiny, text: []const u8, _: []const u8, out: []u32) speech_prepare.Bad![]const u32 {
        if (text.len > 50) return error.LongText;
        for (out[0..text.len], text) |*o, c| o.* = c % 90;
        return out[0..text.len];
    }
    pub fn hear(_: *Tiny, name: []const u8, out: []f32) (speech_prepare.Bad || files.Error)![]const f32 {
        var map = try files.Map.open(name);
        defer map.close();
        const got = out[0 .. map.bytes.len * flow.frame];
        for (map.bytes, 0..) |c, i| flow.Little.sound(c, got[i * flow.frame ..][0..flow.frame]);
        return got;
    }
    pub fn speak(_: *Tiny, frames: []const f32) error{OutOfMemory}![]const f32 {
        const n = frames.len / flow.frame;
        for (sound[0..n], 0..) |*o, i| o.* = std.math.tanh(frames[i * flow.frame]);
        return sound[0..n];
    }
};

test "a run on VoxCPM2: recordings, checkpoints, samples, going on, the result's names" {
    const t = std.testing;
    const S = struct {
        const set = "train-flow-run-test";
        const Little = flow.Little;
        var place: []const u8 = set;
        var pool: Pool = .{};
        var run: Run(Tiny) = undefined;
        var said: [512 << 10]u8 = undefined;
        var n: usize = 0;
        var clock: u64 = 0;
        var kept: [2 << 20]u8 = undefined;
        var network: [Little.bytes]u8 align(8) = undefined;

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
        fn count(what: []const u8) usize {
            return std.mem.count(u8, said[0..n], what);
        }
        fn clean() void {
            var b: [200]u8 = undefined;
            for (0..10) |i| for ([_][]const u8{ "checkpoints", "samples", "more/checkpoints" }) |x| files.removeFolder(std.fmt.bufPrint(&b, set ++ "/{s}/{d}", .{ x, i }) catch unreachable) catch {};
            for ([_][]const u8{ "/checkpoints", "/samples", "/more/checkpoints", "/more/result", "/more/prepared", "/more", "/result", "/prepared", "/model", "" }) |x| files.removeFolder(std.fmt.bufPrint(&b, set ++ "{s}", .{x}) catch unreachable) catch {};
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
            \\{"format":"sbai-training","version":1,"model":{"id":"train-flow-run-test/model","local":true},
            \\"dataset":{"form":"speech"},
            \\"training":{"max_steps":4,"learning_rate":0.01,"batch_size":2,"warmup_steps":2,"schedule":"linear","optimizer":"adamw","save_every":2,"keep_checkpoints":0,"evaluate_every":0.5,"seed":5},
            \\"lora":{"lora_rank":4,"lora_alpha":2,"lora_dropout":0.1},
            \\"speech":{"held_out":1,"sample_text":"two"}}
        );
        try f.file("a.wav", "one two");
        try f.file("b.wav", "four");
        try f.file("c.wav", "six se");
        try f.file("d.wav", "ten");
        try f.file("rows.jsonl",
            \\{"audio":"a.wav","text":"one two"}
            \\{"audio":"b.wav","text":"four"}
            \\{"audio":"c.wav","text":"six se"}
            \\{"audio":"d.wav","text":"ten"}
            \\{"audio":"none.wav","text":"x"}
        );
        try f.finish();
        var m: files.Folder = .{};
        try m.begin(S.set ++ "/model", 0);
        try m.file("model.safetensors", S.Little.write(&S.network));
        try m.file("config.json", "{\"lm_config\":{\"rope_scaling\":{\"short_factor\":[1,1.25,1.5,2]}}}");
        for ([_][]const u8{ "tokenizer.json", "audiovae.pth" }) |name| try m.file(name, "-");
        try m.finish();
    }
    try t.expect(isWanted(S.set) and !isWanted(S.set ++ "/model"));

    try S.go(null);
    try t.expect(S.count("\"type\":\"step\"") == 4 and S.count("\"type\":\"evaluation\"") == 2 and S.count("\"type\":\"checkpoint\"") == 2);
    try t.expect(S.count("3 recordings to learn from, 1 held out") == 1 and S.count("1 rows cannot be used") == 1);
    try t.expect(S.count("\"type\":\"samples\"") == 3 and files.exists(S.set ++ "/samples/0/1.wav") and files.exists(S.set ++ "/samples/4/1.wav"));
    try t.expect(std.mem.endsWith(u8, S.said[0..S.n], "{\"type\":\"done\",\"stopped\":false,\"result\":\"result\"}\n"));
    try t.expect(!files.exists(S.set ++ "/prepared") and files.exists(S.set ++ "/result/adapter_config.json") and files.exists(S.set ++ "/result/about.json"));
    const at = S.set ++ "/result/" ++ adapter_file;
    var len: usize = 0;
    {
        var map = try files.Map.open(at);
        defer map.close();
        len = map.bytes.len;
        @memcpy(S.kept[0..len], map.bytes);
        var storage: [128]safetensors.TensorInfo = undefined;
        const index = try safetensors.Index.parse(map.bytes, &storage);
        // Two layers, one and two, each with four matrices of two halves.
        try t.expectEqual(5 * 4 * 2, index.tensors.len);
        try t.expect(std.mem.indexOf(u8, index.file.headerJson(), "\"sbai_model\":\"voxcpm2\"") != null);
        for ([_][]const u8{ "base_lm.layers.1", "residual_lm.layers.0", "feat_decoder.estimator.decoder.layers.1" }) |name| {
            var b: [200]u8 = undefined;
            const up = index.view(try std.fmt.bufPrint(&b, "base_model.model.{s}.self_attn.o_proj.lora_B.weight", .{name})).?;
            var sum: f64 = 0;
            for (0..up.info.size) |i| sum += @abs(try up.floatAt(i));
            try t.expect(sum > 0 and std.math.isFinite(sum));
        }
    }
    // From the second step on: the same bits.
    try S.go(2);
    try t.expect(S.count("\"type\":\"step\"") == 2);
    {
        var map = try files.Map.open(at);
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
    // Going on with that adapter: a step that moves nothing gives it again.
    {
        var f: files.Folder = .{};
        try f.begin(S.set ++ "/more", 0);
        try f.file("config.json",
            \\{"format":"sbai-training","version":1,"model":{"id":"train-flow-run-test/result","adapter":true,"local":true},
            \\"dataset":{"form":"speech"},"training":{"max_steps":1,"learning_rate":0,"optimizer":"adamw"},"lora":{"lora_rank":8},
            \\"speech":{"folder":"train-flow-run-test"}}
        );
        try f.file("rows.jsonl", "{\"audio\":\"b.wav\",\"text\":\"four\"}\n");
        try f.finish();
    }
    S.place = S.set ++ "/more";
    defer S.place = S.set;
    try t.expect(isWanted(S.place));
    try S.go(null);
    {
        var map = try files.Map.open(S.set ++ "/more/result/" ++ adapter_file);
        defer map.close();
        try t.expectEqualSlices(u8, S.kept[0..len], map.bytes);
    }
}
