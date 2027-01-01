//! A loaded model: opening it with all that was asked for, and reading and
//! writing tokens in one or more conversations at once.
const std = @import("std");
const builtin = @import("builtin");
const exported = @import("model_export");
const page_region = @import("page_region");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const Text = @import("text.sig").Text;
const decoder = @import("decoder.sig");
const Decoder = decoder.Decoder;
const adapter = @import("adapter.sig");
const kept = @import("kept.sig");
const Shelf = @import("shelf.sig").Shelf;
const card = @import("card.sig");
const cards = @import("cards.sig");
const guess = @import("guess.sig");
const blocks = @import("blocks.sig");
const folder = @import("folder.sig");
const ears = @import("ears.sig");
const pages = @import("pages.sig");
const Head = @import("head.sig").Head;
const Drafter = @import("dflash.sig").Drafter;
const Look = @import("look.sig").Look;
pub const chat = @import("chat.sig");

pub const most_context = 1 << 18;
pub const most_vocabulary = (1 << 18) + 1024;
pub const most_slots = 64;
/// Tokens of answers in one pass, with guesses, when many are served.
pub const most_said = 192;
pub const most_adapters = adapter.most;

pub const Options = struct {
    context: usize = 4096,
    threads: usize = 1,
    /// Everything as f32, to prove the fast paths against.
    exact: bool = false,
    /// Bytes of each card's memory that may be taken; 0 leaves them alone.
    card: u64 = std.math.maxInt(u64),
    cards: cards.Wish = .{},
    /// Layers that may go there, on all cards together.
    card_layers: usize = std.math.maxInt(usize),
    /// The experts of this many of the first layers stay with the processor
    /// while the rest of those layers may go to the card.
    experts_here: usize = 0,
    /// Conversations at once; each has all of `context`.
    slots: usize = 1,
    /// Numbers of the memory of what was read.
    kind: kept.Kind = .f16,
    /// Of models whose layers keep only a window of the text: how far a
    /// conversation can go back without being read again.
    spare: usize = (decoder.Plan{ .context = 0 }).spare,
    /// Tokens of a prompt read at once.
    batch: usize = card.usual_batch,
    /// And between two tokens of answers that are written meanwhile; 0
    /// leaves it to the server.
    shared_batch: usize = 0,
    /// Megabytes of the longest request.
    line_mb: usize = 1,
    /// Takes the place of the template in the model's file.
    template: ?[]const u8 = null,
    adapters: []const Given = &.{},
    weights: Weights = .mapped,
    /// What the weights are rounded to when the model is a folder.
    round: folder.Round = .f16,
    /// Where to keep conversations, and how many bytes of them.
    shelf: ?[]const u8 = null,
    shelf_bytes: u64 = 10 << 30,
    /// Guesses at the next tokens, `ahead` at once: from the conversation
    /// itself, and by a small model with the same tokens.
    look_up: bool = false,
    draft: ?Draft = null,
    ahead: usize = 8,
    /// What makes recordings readable for the model.
    hearing: ?Hearing = null,
    /// How a diffusion model writes; null: such a model is refused.
    blocks: ?blocks.Way = null,
    /// Made for many answers at once: see `Plan.serve`.
    serve: bool = false,
    /// See `Card.spin`: for a machine that does nothing else.
    spin: bool = false,
    /// Bytes of each card that all conversations share, each as long as it is;
    /// 0: each has all of `context` for itself. Only with `serve`.
    pool: u64 = 0,
    /// Passes between two reports of how long each kernel takes; 0: none.
    times: usize = 0,
    /// For tests: also guesses that do not pay.
    guess_always: bool = false,

    pub const Draft = struct { engine: *Engine, path: []const u8, card_layers: usize = std.math.maxInt(usize), kind: kept.Kind = .f16 };
    pub const Hearing = struct { ears: *ears.Ears, path: []const u8 };
    pub const Given = struct { path: []const u8, strength: f32 = 1 };
    /// Only those that the processor multiplies with: the file's own pages,
    /// a copy of them, or the pages held so that they are never put aside.
    pub const Weights = enum { mapped, read, locked };
};

/// Keep it static: it does not move once open.
pub const Engine = struct {
    model: model.Model = undefined,
    text: Text = .{},
    chat: chat.State = .{},
    decoder: Decoder = undefined,
    card: cards.Cards = .{},
    pool: Pool = .{},
    /// Its own threads, or those of the model it guesses for.
    workers: *Pool = undefined,
    /// The small model that guesses.
    draft: ?*Engine = null,
    /// Or a head that reads what this model's layers make.
    ahead: ?*Head = null,
    /// Or one that guesses a block of tokens in one pass.
    drafter: ?*Drafter = null,
    ears: ?*ears.Ears = null,
    /// The token that stands before a recording.
    sound_begins: u32 = 0,
    /// The template in the file says nothing of recordings: ours is used.
    own_template: bool = false,
    look_up: bool = false,
    guess_always: bool = false,
    /// Of a diffusion model: how it writes, and its token for a blank.
    blocks: ?blocks.Way = null,
    blank: u32 = 0,
    shared_batch: usize = 0,
    head: page_region.Region = undefined,
    body: page_region.Region = undefined,
    maps: [model.most_parts]std.Io.File.MemoryMap = undefined,
    /// In place of the maps when the model came as a folder.
    made: page_region.Region = .{},
    space: exported.Storage = undefined,
    rooms: exported.Storage = undefined,
    why: [500]u8 = undefined,
    why_len: usize = 0,

    adapters: [adapter.most]adapter.Adapter = @splat(.{}),
    adapter_count: usize = 0,
    own_weights: page_region.Region = .{},
    /// Bytes of weights that could not be held in memory.
    not_locked: usize = 0,
    shelf: ?Shelf = null,
    /// Tells the model, its memory's form and its places from others.
    print: u64 = 0,
    rows: [card.batch]decoder.Row = undefined,
    /// What happens in the model, for those who look; the next passes tell it.
    look: Look = .{},
    looked: ?*Look = null,

    /// `progress.at(fraction)` is called as it goes. On an error the second
    /// value says why.
    pub fn open(e: *Engine, io: std.Io, path: []const u8, options: Options, progress: anytype) error{LoadFailed}!void {
        e.load(io, path, options, null, progress) catch |err| {
            e.explain(err, .{ .context = options.context, .slots = options.slots });
            return error.LoadFailed;
        };
    }
    fn explain(e: *Engine, err: anyerror, plan: decoder.Plan) void {
        e.model.why = switch (err) {
            error.Unsupported => e.model.why,
            error.Damaged => "the model file is damaged or not complete",
            error.WrongTemplate => e.why[0..e.why_len],
            error.NotEnoughMemory, error.WorkspaceFull, error.MemoryReservationFailed => std.fmt.bufPrint(&e.why, "there is not enough memory for this model with {d} conversation(s) of {d} tokens", .{ plan.slots, plan.context }) catch unreachable,
            error.FileNotFound => "the model file is not there",
            error.CardFailed, error.CardFull => std.fmt.bufPrint(&e.why, "the graphics card failed: {s}", .{e.card.trouble()}) catch "the graphics card failed",
            else => std.fmt.bufPrint(&e.why, "the model file can not be read: {s}", .{@errorName(err)}) catch unreachable,
        };
    }
    pub fn problem(e: *const Engine) []const u8 {
        return e.model.why;
    }

    /// The chat template of a model that is not loaded, a file or a folder.
    /// `room` is for that of a folder. Null: `problem` says why.
    pub fn templateOf(e: *Engine, io: std.Io, path: []const u8, room: []u8) ?[]const u8 {
        return e.findTemplate(io, path, room) catch |err| {
            e.explain(err, .{ .context = 0 });
            return null;
        };
    }
    fn findTemplate(e: *Engine, io: std.Io, path: []const u8, room: []u8) anyerror![]const u8 {
        const m = &e.model;
        m.why = "";
        if (folder.isOne(path)) {
            var name: [4096]u8 = undefined;
            const dir = std.Io.Dir.cwd();
            if (dir.readFile(io, try std.fmt.bufPrint(&name, "{s}/chat_template.jinja", .{path}), room)) |all| {
                return if (all.len < room.len) all else m.no("the chat template is too long", .{});
            } else |_| {}
            const half = room.len / 2;
            const all = dir.readFile(io, try std.fmt.bufPrint(&name, "{s}/tokenizer_config.json", .{path}), room[0..half]) catch return m.no("the folder has no chat template", .{});
            var given = train.json.Value.parse(all).get("chat_template");
            if (given.isArray()) {
                var it = given.items();
                given = while (it.next()) |x| {
                    var b: [16]u8 = undefined;
                    if (std.mem.eql(u8, x.get("name").text(&b) catch "", "default")) break x.get("template");
                } else return m.no("the folder has no usual chat template", .{});
            }
            if (!given.isString()) return m.no("the folder has no chat template", .{});
            return given.text(room[half..]) catch m.no("the chat template is damaged or too long", .{});
        }
        e.head = try page_region.reserve(192 << 20);
        e.space = .init(e.head.bytes);
        e.maps[0] = try map(io, path);
        m.space = &e.space;
        m.part_count = 0;
        try m.add(e.maps[0].memory);
        return m.text("tokenizer.chat_template") orelse m.no("the file has no chat template", .{});
    }

    /// `big`: the model that this one guesses for.
    fn load(e: *Engine, io: std.Io, path: []const u8, options: Options, big: ?*Engine, progress: anytype) anyerror!void {
        const m = &e.model;
        m.why = "";
        e.head = try page_region.reserve((192 << 20) + chat.State.roomFor(options.line_mb) - chat.State.roomFor(1) + (options.line_mb - 1) * (4 << 20));
        e.space = .init(e.head.bytes);
        const is_folder = folder.isOne(path);
        if (is_folder) {
            try folder.read(m, path, options.round, options.threads, &e.made, progress);
        } else e.maps[0] = try map(io, path);
        try m.open(&e.space, if (is_folder) e.made.bytes else e.maps[0].memory);
        const parts = m.partsWanted();
        const tail = "-00001-of-00001.gguf";
        if (parts > model.most_parts or (parts > 1 and (path.len < tail.len or !std.mem.eql(u8, path[path.len - tail.len ..][0..10], tail[0..10]))))
            return m.no("this is not the first of the model's {d} files", .{parts});
        for (1..parts) |i| {
            var name: [1024]u8 = undefined;
            const next = std.fmt.bufPrint(&name, "{s}-{d:0>5}{s}", .{ path[0 .. path.len - tail.len], i + 1, path[path.len - tail.len + 6 ..] }) catch return error.NameTooLong;
            e.maps[i] = map(io, next) catch |err| return if (err == error.FileNotFound) m.no("part {d} of the model's {d} files is missing", .{ i + 1, parts }) else err;
            try m.add(e.maps[i].memory);
        }
        try m.read(options.context);
        try e.text.openIn(m, options.line_mb * (4 << 20));
        if (std.mem.startsWith(u8, m.family.name, "qwen")) if (e.text.unwritten()) |blank| {
            var way = options.blocks orelse return m.no("it is a diffusion model, which fills in blocks of words in place of writing one after the other, and it can not be used for this", .{});
            if (!blocks.known(e.text.texts[blank])) return m.no("it is a diffusion model of a kind that this engine does not run; SDAR is one that it runs", .{});
            var key: [80]u8 = undefined;
            if (way.length == 0) way.length = m.number(std.fmt.bufPrint(&key, "{s}.block_size", .{m.family.name}) catch unreachable) orelse
                blocks.lengthIn(m.name) orelse blocks.lengthIn(path) orelse 4;
            if (!blocks.possible(way.length)) return m.no("blocks of {d} tokens can not be done; 4, 8, 16, 32 and 64 can", .{way.length});
            if (options.context < 2 * way.length) return m.no("the context must hold at least two blocks of {d} tokens", .{way.length});
            if (way.rounds == 0 or way.rounds > way.length) way.rounds = way.length;
            e.blocks = way;
            e.blank = blank;
        };
        if (m.vocabulary > most_vocabulary) return m.no("its vocabulary is larger than this engine holds", .{});
        if (big) |b| {
            // Tokens go from one to the other as numbers.
            const theirs = b.text.texts;
            const same = e.text.texts.len >= theirs.len and for (theirs, b.text.kinds, e.text.texts[0..theirs.len]) |x, kind, y| {
                if (kind != .unused and !std.mem.eql(u8, x, y)) break false;
            } else true;
            if (!same) return m.no("its tokens are not those of the large model", .{});
        } else {
            const template = options.template orelse m.text("tokenizer.chat_template") orelse return m.no("the file has no chat template, so it is not known how to talk with this model", .{});
            e.chat.openFor(template, try e.space.take(u8, chat.State.roomFor(options.line_mb)), options.line_mb);
            e.chat.begins = e.text.begins;
            e.chat.borrowed = e.blocks != null;
            if (e.text.bos) |id| e.chat.bos = e.text.texts[id];
            if (e.text.eos) |id| e.chat.eos = e.text.texts[id];
            if (options.template != null) if (e.chat.wrong(&e.why)) |why| {
                e.why_len = why.len;
                return error.WrongTemplate;
            };
        }
        for (options.adapters, 0..) |given, i| {
            try e.adapters[i].open(m, i, io, given.path, given.strength);
            e.adapter_count = i + 1;
        }

        const slots = std.math.clamp(options.slots, 1, most_slots);
        // A diffusion model has nothing to guess: it writes a block at once.
        const block = if (e.blocks) |way| way.length else 1;
        const guesses = block == 1 and (big != null or options.look_up or options.draft != null);
        const plan: decoder.Plan = .{
            .context = @min(options.context, @min(m.context, most_context)) / block * block,
            .block = block,
            .slots = slots,
            .kind = options.kind,
            .spare = options.spare,
            // Beside a token of every answer there is room for prompts.
            .batch = @max(1, @max(options.batch, if (options.serve) @as(usize, most_said + 2 * most_slots) else 0) / block) * block,
            .experts_here = options.experts_here,
            .serve = options.serve,
            .spin = options.spin,
            .shared = options.serve and options.pool > 0,
            // No more rows at once than for the most answers.
            .ahead = if (!guesses) 0 else @min(@min(options.ahead, guess.most), if (options.serve) guess.most else most_slots / slots - 1),
            .reach = if (guesses and options.serve) guess.reach else 0,
            .said = if (guesses and options.serve) @min(most_said, slots * (1 + @min(options.ahead, guess.most))) else 0,
        };
        e.look_up = options.look_up and guesses;
        e.guess_always = options.guess_always;
        e.shared_batch = options.shared_batch;
        e.workers = &e.pool;
        if (big) |b| e.workers = b.workers else try e.pool.start(options.threads);
        if (options.hearing) |h| {
            e.sound_begins = e.text.special("[BEGIN_AUDIO]") orelse return m.no("this chat model has no token for recordings, so a file for hearing does not suit it", .{});
            h.ears.open(io, h.path, e.workers, m.width) catch |err| {
                const why = switch (err) {
                    error.Unsupported => h.ears.m.why,
                    error.Damaged => "it is damaged or not complete",
                    error.NotEnoughMemory => "there is not enough memory",
                };
                return m.no("the file for hearing can not be used: {s}", .{why[0..@min(why.len, 190)]});
            };
            e.ears = h.ears;
            // Its pages were copied.
            if (builtin.os.tag == .windows) _ = VirtualUnlock(h.ears.map.?.memory.ptr, h.ears.map.?.memory.len) else if (h.ears.map.?.section != null) pages.drop(h.ears.map.?.memory);
            e.own_template = options.template == null and std.mem.find(u8, e.chat.source, "AUDIO]") == null;
            if (e.own_template) e.chat.source = ears.template;
        }
        // The small model comes first: it gains only when it is fast.
        var wish = options.cards;
        if (plan.shared and options.pool != std.math.maxInt(u64)) wish.aside += options.pool;
        const reads = @max(Decoder.linesOf(plan), @max(plan.batch, decoder.batch));
        if (options.draft) |d| if (plan.ahead > 0 and !folder.isOne(d.path)) {
            var its = map(io, d.path) catch |err| return m.no("the model that guesses can not be read: {s}", .{@errorName(err)});
            if (Drafter.isOne(its.memory, &e.space)) {
                errdefer its.destroy(io);
                const x = &(try e.space.take(Drafter, 1))[0];
                x.* = .{ .map = its };
                x.open(its.memory, m, slots, &e.space) catch |err| {
                    if (err == error.NotEnoughMemory) return err;
                    const why = x.problem();
                    return m.no("the model that guesses can not be used: {s}", .{why[0..@min(why.len, 180)]});
                };
                e.drafter = x;
                if (d.card_layers > 0) wish.aside += x.aside(@max(@min(plan.batch, card.batch), Decoder.linesOf(plan)));
            } else its.destroy(io);
        };
        errdefer if (e.drafter) |x| {
            x.close();
            x.map.?.destroy(io);
            e.drafter = null;
        };
        if (options.draft) |d| if (plan.ahead > 0 and e.drafter == null) {
            const h = &(try e.space.take(Head, 1))[0];
            h.* = .{};
            if (Head.kindAt(&h.memory, d.path) != null) {
                var why: []const u8 = "";
                h.open(&e.decoder, m, e.workers, d.path, plan.slots, plan.context, @max(Decoder.linesOf(plan), @max(plan.batch, decoder.batch)), &why) catch
                    return m.no("the model that guesses can not be used: {s}", .{why[0..@min(why.len, 180)]});
                e.ahead = h;
            } else h.close();
        };
        errdefer if (e.ahead) |h| h.close();
        if (options.draft) |d| if (plan.ahead > 0 and e.ahead == null and e.drafter == null) {
            // It is small: of the cards that were named it gets the first.
            var one = options.cards;
            one.count = @min(1, one.count);
            one.share_count = 0;
            one.each_layer = false;
            d.engine.load(io, d.path, .{ .context = plan.context, .slots = plan.slots, .ahead = @min(plan.ahead, most_slots / plan.slots - 1), .kind = d.kind, .spare = options.spare, .card = options.card, .cards = one, .card_layers = d.card_layers, .threads = options.threads, .round = options.round, .exact = options.exact }, e, Silent{}) catch |err| {
                d.engine.explain(err, plan);
                const why = d.engine.problem();
                return m.no("the model that guesses can not be used: {s}", .{why[0..@min(why.len, 180)]});
            };
            e.draft = d.engine;
        };
        if (options.card > 0 and options.card_layers > 0 and !options.exact) e.card.open(m, plan, &wish, options.card, options.card_layers, if (e.draft) |d| &d.card else null, &e.space) catch |err| return switch (err) {
            error.NoSuchCard => m.no("a graphics card that was chosen for it is not there", .{}),
            else => err,
        };
        errdefer e.card.close();
        if (options.times > 0 and e.card.m != null and big == null) {
            const times = &@import("card_times.sig").all;
            times.every = options.times;
            e.card.parts[0].card.times = times;
        }
        if (e.drafter) |x| {
            // Before the card is closed, should something fail from here on.
            errdefer x.close();
            try x.settle(&e.decoder, &e.card, e.workers, reads, options.draft.?.card_layers > 0, options.exact);
            if (x.why.len > 0) std.log.warn("the model that guesses runs on the processor: {s}", .{x.why});
            for (e.card.parts[0..e.card.count]) |*p| p.drafter = x;
        }
        errdefer if (e.drafter) |x| x.close();
        e.body = try page_region.reserve(Decoder.bytesFor(m, &e.card, plan, e.workers.helpers + 1));
        e.rooms = .init(e.body.bytes);
        try e.decoder.open(m, &e.card, e.workers, plan, &e.rooms);
        e.decoder.engine.exact = options.exact;
        e.decoder.ahead = e.ahead;
        e.decoder.drafter = e.drafter;

        // Every page that the processor needs is read once, so that the first
        // answer does not wait for the disk.
        const Counted = struct {
            to: @TypeOf(progress),
            total: u64,
            done: u64 = 0,
            from: f32,
            pub fn more(c: *@This(), bytes: u64) !void {
                c.done += bytes;
                const part: f32 = @floatCast(@as(f64, @floatFromInt(c.done)) / @as(f64, @floatFromInt(c.total)));
                try c.to.at(@min(1, c.from + (1 - c.from) * part));
            }
        };
        const head: []const u8 = if (e.card.m != null or m.out.bytes.ptr == m.words.bytes.ptr) "" else m.out.bytes;
        var counted: Counted = .{ .to = progress, .from = if (is_folder) folder.share else 0, .total = e.card.weightBytes() + m.words.bytes.len + head.len };
        for (m.layers, 0..) |*l, i| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                if (e.decoder.needs(i, name)) counted.total += @field(l, name).bytes.len;
            }
        };
        try e.touch(m.words.bytes, &counted);
        try e.touch(head, &counted);
        for (m.layers, 0..) |*l, i| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                if (e.decoder.needs(i, name)) try e.touch(@field(l, name).bytes, &counted);
            }
        };
        if (e.card.m != null) {
            var bytes = try page_region.reserve(card.Part.staging);
            defer bytes.close();
            try e.card.load(e.workers, bytes.bytes, &counted);
            if (e.drafter) |x| {
                try x.load(bytes.bytes);
                var i: usize = 0;
                while (x.gone(i)) |old| : (i += 1) {
                    if (builtin.os.tag == .windows) _ = VirtualUnlock(old.ptr, old.len) else if (x.map.?.section != null) pages.drop(old);
                }
            }
        }
        if (plan.shared) {
            if (!e.decoder.serves()) return m.no("--pool needs a graphics card that holds the whole model", .{});
            try e.card.fill(options.pool);
            if (!e.decoder.fits(0, plan.context)) return m.no("the card's memory that is left for conversations does not hold one of {d} tokens", .{plan.context});
        }
        for (e.decoder.strengths) |*all| all.* = e.usual();
        e.print = e.fingerprint(options.exact);
        if (e.ears) |x| e.print = std.hash.Wyhash.hash(e.print, x.one.bytes[0..@min(4096, x.one.bytes.len)]);
        try e.settle(options.weights);
        if (options.shelf) |place| {
            e.shelf = .{ .folder = place, .limit = options.shelf_bytes, .io = io };
            if (!e.shelf.?.ready()) return m.no("the folder for kept conversations can not be used: {s}", .{place[0..@min(place.len, 160)]});
        }
    }
    /// What a conversation gets of each adapter unless it says.
    pub fn usual(e: *const Engine) decoder.Strengths {
        var all: decoder.Strengths = @splat(0);
        for (all[0..e.adapter_count], e.adapters[0..e.adapter_count]) |*to, *a| to.* = a.strength;
        return all;
    }
    fn fingerprint(e: *const Engine, exact: bool) u64 {
        const m = &e.model;
        var h = std.hash.Wyhash.hash(@backingInt(e.decoder.plan.kind), m.family.name);
        for ([_]usize{ m.width, m.layers.len, m.heads, m.groups, m.head, m.vocabulary, @intFromBool(exact) }) |x| h = std.hash.Wyhash.hash(h, std.mem.asBytes(&x));
        for (m.turns) |all| h = std.hash.Wyhash.hash(h, std.mem.sliceAsBytes(all));
        if (decoder.ringOf(m, e.decoder.plan)) |places| h = std.hash.Wyhash.hash(h, std.mem.asBytes(&places));
        if (e.blocks) |way| h = std.hash.Wyhash.hash(h, std.mem.asBytes(&way.length));
        // A little of each matrix tells one training from another.
        for (m.layers) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                const w = &@field(l, name);
                // (what was kept before there were gates stays good)
                if ((comptime !std.mem.eql(u8, name, "attention_gate")) or w.out > 0) h = std.hash.Wyhash.hash(h, w.bytes[0..@min(4096, w.bytes.len)]);
            }
        };
        return h;
    }
    /// That of the memory of a conversation with these adapters.
    pub fn printOf(e: *const Engine, strengths: *const decoder.Strengths) u64 {
        var h = e.print;
        for (strengths[0..e.adapter_count], e.adapters[0..e.adapter_count]) |x, *a| {
            if (x != 0) h = std.hash.Wyhash.hash(h ^ a.print, std.mem.asBytes(&x));
        }
        return h;
    }

    /// A type of the processor's weights that is slow there.
    pub fn slowType(e: *const Engine) ?[]const u8 {
        for (e.model.layers, 0..) |*l, i| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                const w = &@field(l, name);
                if (w.out > 0 and e.decoder.needs(i, name) and @import("rows.sig").Engine.slow(w)) return w.type.label();
            }
        };
        return null;
    }

    /// Lets go of the pages that went to the card, and copies or holds those
    /// that the processor needs.
    fn settle(e: *Engine, how: Options.Weights) !void {
        const m = &e.model;
        const tied = m.out.bytes.ptr == m.words.bytes.ptr;
        for (m.layers, 0..) |*l, i| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                if (!e.decoder.needs(i, name)) e.release(@field(l, name).bytes);
            }
        };
        if (e.card.m != null and !tied) e.release(m.out.bytes);
        if (how == .mapped or (how == .read and e.made.bytes.len > 0)) return;
        const list = try e.space.take(*[]const u8, 2 + m.layers.len * @typeInfo(model.Layer).@"struct".field_names.len);
        list[0] = &m.words.bytes;
        var n: usize = 1;
        if (e.card.m == null and !tied) {
            list[1] = &m.out.bytes;
            n = 2;
        }
        for (m.layers, 0..) |*l, i| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) {
                if (@field(l, name).bytes.len > 0 and e.decoder.needs(i, name)) {
                    list[n] = &@field(l, name).bytes;
                    n += 1;
                }
            }
        };
        var all: usize = 0;
        for (list[0..n]) |x| all += std.mem.alignForward(usize, x.len, 64);
        if (how == .locked) {
            e.not_locked = all;
            if (builtin.os.tag != .windows) {
                pages.allowHeld(all);
                e.not_locked = 0;
                for (list[0..n]) |x| if (!pages.hold(x.*)) {
                    e.not_locked += x.len;
                };
                return;
            }
            // A program may hold as much as its least working set.
            var least: usize = 0;
            var most: usize = 0;
            const me = GetCurrentProcess();
            if (GetProcessWorkingSetSize(me, &least, &most) != 0) _ = SetProcessWorkingSetSize(me, least + all + (64 << 20), @max(most, least + all + (512 << 20)));
            e.not_locked = 0;
            for (list[0..n]) |x| if (VirtualLock(x.ptr, x.len) == 0) {
                e.not_locked += x.len;
            };
            return;
        }
        e.own_weights = try page_region.reserve(all);
        var at: usize = 0;
        for (list[0..n]) |x| {
            const to = e.own_weights.bytes[at..][0..x.len];
            const copy: Copy = .{ .to = to, .from = x.* };
            e.workers.each((to.len + Touch.step - 1) / Touch.step, &copy);
            e.release(x.*);
            x.* = to;
            at += std.mem.alignForward(usize, x.len, 64);
        }
        if (tied) m.out.bytes = m.words.bytes;
    }
    const Copy = struct {
        to: []u8,
        from: []const u8,
        pub fn run(c: *const Copy, part: usize) void {
            const at = part * Touch.step;
            const n = @min(Touch.step, c.to.len - at);
            @memcpy(c.to[at..][0..n], c.from[at..][0..n]);
        }
    };
    /// The pages stay in the file, and in memory only while nobody else wants
    /// the room. Those made from a folder are gone.
    fn release(e: *Engine, bytes: []const u8) void {
        if (e.made.bytes.len > 0 and bytes.len > 0) e.made.discard(@intFromPtr(bytes.ptr) - @intFromPtr(e.made.bytes.ptr), bytes.len) catch {};
        // Unlocking what was never locked takes it out of the working set.
        if (builtin.os.tag == .windows and bytes.len > 0) _ = VirtualUnlock(bytes.ptr, bytes.len);
        if (builtin.os.tag != .windows and e.fromFile(bytes)) pages.drop(bytes);
    }
    /// Whether they are pages of the model's file: they can be read again.
    fn fromFile(e: *const Engine, bytes: []const u8) bool {
        if (e.made.bytes.len > 0 or bytes.len == 0) return false;
        const at = @intFromPtr(bytes.ptr);
        for (e.maps[0..e.model.part_count]) |*x| {
            const from = @intFromPtr(x.memory.ptr);
            // Without a section the system could not map it, and it is a copy.
            if (at >= from and at + bytes.len <= from + x.memory.len) return x.section != null;
        }
        return false;
    }
    extern "kernel32" fn VirtualLock(*const anyopaque, usize) callconv(.winapi) c_int;
    extern "kernel32" fn VirtualUnlock(*const anyopaque, usize) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
    extern "kernel32" fn GetProcessWorkingSetSize(*anyopaque, *usize, *usize) callconv(.winapi) c_int;
    extern "kernel32" fn SetProcessWorkingSetSize(*anyopaque, usize, usize) callconv(.winapi) c_int;
    pub fn close(e: *Engine, io: std.Io) void {
        if (e.draft) |d| d.close(io);
        if (e.ahead) |h| h.close();
        if (e.drafter) |x| {
            x.close();
            x.map.?.destroy(io);
        }
        e.look.close();
        if (e.ears) |x| x.close();
        e.pool.stop();
        e.card.close();
        for (e.adapters[0..e.adapter_count]) |*a| a.close(io);
        e.own_weights.close();
        if (e.made.bytes.len == 0) for (e.maps[0..e.model.part_count]) |*x| x.destroy(io);
        e.made.close();
        e.body.close();
        e.head.close();
    }
    pub fn map(io: std.Io, path: []const u8) !std.Io.File.MemoryMap {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = try file.length(io);
        if (size == 0) return error.Damaged;
        // Without `populate` Windows refuses, and all of the file would be
        // read into the heap instead. Linux would not return before all of it
        // was read; there `pages.soon` asks for what is needed, in time.
        return file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true, .write = false }, .populate = builtin.os.tag == .windows });
    }
    fn touch(e: *Engine, bytes: []const u8, counted: anytype) !void {
        var at: usize = 0;
        while (at < bytes.len) {
            const now = bytes[at..@min(bytes.len, at + (64 << 20))];
            pages.soon(now);
            const part: Touch = .{ .bytes = now };
            e.workers.each((now.len + Touch.step - 1) / Touch.step, &part);
            at += now.len;
            try counted.more(now.len);
        }
    }
    const Touch = struct {
        const step = 1 << 20;
        bytes: []const u8,
        pub fn run(s: *const Touch, part: usize) void {
            const all = s.bytes[part * step .. @min(s.bytes.len, (part + 1) * step)];
            var i: usize = 0;
            while (i < all.len) : (i += 4096) std.mem.doNotOptimizeAway(all[i]);
        }
    };

    /// Reads a part of a prompt: at most `decoder.batch` tokens, the first of
    /// them at place `at`. `heard`: the rows, when they are of a recording.
    pub fn read(e: *Engine, slot: usize, tokens: []const u32, heard: ?[]const f32, at: usize, stop: anytype) !void {
        for (e.rows[0..tokens.len], 0..) |*row, i| row.* = .{ .slot = @intCast(slot), .place = @intCast(at + i) };
        try e.decoder.read(.{ .tokens = tokens, .rows = e.rows[0..tokens.len], .heard = heard, .prompt = true, .scores = .none, .look = e.looked }, stop);
    }
    /// One more token in each of some conversations; `scores` then has a line
    /// for each. The last token of a prompt is read so too: a prompt read anew
    /// and one that was kept then give the same scores, and with them the
    /// same answer for a seed.
    pub fn write(e: *Engine, tokens: []const u32, rows: []const decoder.Row) !void {
        try e.decoder.read(.{ .tokens = tokens, .rows = rows, .look = e.looked }, Never{});
    }
    /// A round of the block at place `at`, whose earlier blocks were read:
    /// a token for each blank, the likeliest or what `sampler` picks, of which
    /// the surest stay. How sure it is of one is its probability among all
    /// tokens, before a sampler narrows them.
    pub fn fill(e: *Engine, slot: usize, b: *blocks.Block, at: usize, sampler: anytype) (card.Error || error{ Cancelled, InvalidLogits })!void {
        const n = e.decoder.plan.block;
        var tokens: [blocks.most]u32 = undefined;
        for (tokens[0..n], e.rows[0..n], 0..) |*token, *row, i| {
            token.* = if (b.has(i)) b.cells[i] else e.blank;
            row.* = .{ .slot = @intCast(slot), .place = @intCast(at + i) };
        }
        try e.write(tokens[0..n], e.rows[0..n]);
        var found: [blocks.most]blocks.Found = @splat(.{});
        const search: Search = .{ .e = e, .b = b, .found = &found };
        e.workers.each(n, &search);
        for (found[0..n], 0..) |*x, i| if (!b.has(i)) {
            if (!(x.share > 0 and x.share <= 1)) return error.InvalidLogits;
            if (@TypeOf(sampler) != @TypeOf(null)) if (sampler) |s| {
                const all = e.decoder.logits[i * e.model.vocabulary ..][0..e.text.texts.len];
                const token = try s.pick(all);
                x.* = .{ .token = token, .share = x.share * @exp(all[token] - all[x.token]) };
            };
        };
        b.keep(found[0..n], e.blocks.?);
    }
    const Search = struct {
        e: *Engine,
        b: *const blocks.Block,
        found: []blocks.Found,
        pub fn run(s: *const Search, i: usize) void {
            if (s.b.has(i)) return;
            const all = s.e.scores(i);
            all[s.e.blank] = -1e30;
            s.found[i] = blocks.likeliest(all);
        }
    };
    /// The scores of all tokens that end an answer go to the first of them.
    pub fn scores(e: *Engine, row: usize) []f32 {
        const all = e.decoder.logits[row * e.model.vocabulary ..][0..e.text.texts.len];
        const ends = e.text.ends[0..e.text.end_count];
        for (ends[1..]) |id| {
            all[ends[0]] = @max(all[ends[0]], all[id]);
            all[id] = -1e30;
        }
        return all;
    }
};
const Silent = struct {
    pub fn at(_: Silent, _: f32) !void {}
};
pub const Never = struct {
    pub fn now(_: Never) bool {
        return false;
    }
};

pub const Codec = struct {
    text: *Text,
    pub const chat = @import("chat.sig");

    pub fn encode(c: *Codec, text: []const u8, out: []u32) !usize {
        return c.text.encode(text, out);
    }
    pub fn addedAt(c: *const Codec, text: []const u8) ?@import("text.sig").Added {
        return c.text.addedAt(text);
    }
    /// The server asks for the tokens that end an answer by Qwen's names.
    pub fn special(c: *const Codec, _: []const u8) ?u32 {
        return c.text.ends[0];
    }
    pub fn decode(c: *Codec, id: u32, first: bool, out: []u8) ![]const u8 {
        return c.text.decode(id, first, out);
    }
    pub fn size(c: *const Codec) usize {
        return c.text.texts.len;
    }
};
