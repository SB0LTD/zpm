//! The forward pass of the family, and the processor's memory of what was
//! read. The first layers run on the processor and the rest, when there is a
//! card, on the card.
const std = @import("std");
const matrix = @import("train").matrix.Matrix(f32);
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const rows = @import("rows.sig");
const model = @import("model.sig");
const card = @import("card.sig");
const Cards = @import("cards.sig").Cards;
const kept = @import("kept.sig");
const adapter = @import("adapter.sig");
const Look = @import("look.sig").Look;
const Line = @import("card_rounds.sig").Few;
const Model = model.Model;
const Storage = exported.Storage;

/// Tokens the processor reads at once.
pub const batch = 128;

/// Where a token stands: in which conversation, and there.
pub const Row = extern struct { slot: u32, place: u32 };
/// How much of each adapter a conversation gets.
pub const Strengths = [adapter.most]f32;
pub const Plan = struct {
    /// Places of each conversation, and how many there may be at once.
    context: usize,
    slots: usize = 1,
    kind: kept.Kind = .f16,
    /// Tokens of a prompt read at once; cut to what there are kernels for.
    batch: usize = card.usual_batch,
    /// Tokens of an answer that are guessed at once.
    ahead: usize = 0,
    /// Those from the conversation itself, when they can be more.
    reach: usize = 0,
    /// Tokens of answers and guesses in one pass when these share the room, so
    /// that a few answers may have many guesses; 0: room for all of each.
    said: usize = 0,
    /// The experts of this many of the first layers stay with the processor,
    /// also when the rest of the layer is on the card.
    experts_here: usize = 0,
    /// Tokens of a block, a power of two up to `blocks.most`: a token sees all
    /// of its block and what is before it. 1: it sees none after itself.
    block: usize = 1,
    /// Rows of several conversations go through the card together, in the ways
    /// that are fastest for many at once: what one gives may then differ in
    /// its last bits with the others. See `Decoder.launch`.
    serve: bool = false,
    /// See `Card.spin`.
    spin: bool = false,
    /// The conversations share the card's memory: each has as much of it as it
    /// is long, see card_book.sig. Only with `serve`.
    shared: bool = false,
    /// Places that the layers which see only a window keep beyond it, in the
    /// families where they are a ring: so far back a conversation can go
    /// without being read again.
    spare: usize = 4096,
};
/// The places of the text that a layer keeps of each conversation: all, or a
/// ring that holds its window for each of the rows that are read at once.
pub fn placesOf(m: *const Model, plan: Plan, layer: usize) usize {
    if (!m.family.ring or !m.near(layer)) return plan.context;
    const together = @max(@min(plan.batch, card.batch), Decoder.linesOf(plan));
    // (no fewer than the threads of a kernel, which go along it side by side)
    return @min(plan.context, std.mem.alignForward(usize, m.window - 1 + together + plan.spare, 128));
}
/// The places of the layers that leave the beginning of a text out; null when
/// all layers keep all of it.
pub fn ringOf(m: *const Model, plan: Plan) ?usize {
    return for (0..m.layers.len) |i| {
        const places = placesOf(m, plan, i);
        if (places < plan.context) break places;
    } else null;
}
/// Whether a conversation that was read up to `reached` can go on after its
/// first `common` places: a ring of `places` still has what they are asked for.
pub fn stillThere(window: usize, places: usize, reached: usize, common: usize) bool {
    return reached <= places or common - @min(common, window - 1) >= reached - places;
}
/// Whether a layer that may be on the card has its experts here.
pub fn expertsHere(m: *const Model, plan: Plan, layer: usize) bool {
    return layer < plan.experts_here and m.layers[layer].router.out > 0;
}
/// For tests: the experts that each token of a text goes to, layer by layer.
pub const Choices = struct {
    all: []u32,
    places: usize,
    used: usize,
    /// They are taken from here; else they are written down.
    given: bool = false,

    pub fn of(c: *const Choices, layer: usize, place: usize) []u32 {
        return c.all[(layer * c.places + place) * c.used ..][0..c.used];
    }
};
pub const Ask = struct {
    tokens: []const u32,
    rows: []const Row,
    /// Rows of numbers in the place of these tokens' words.
    heard: ?[]const f32 = null,
    /// Tokens of a prompt: they follow each other in one conversation, and
    /// the card may round a little more. Others are each of any conversation,
    /// and what one gives does not depend on the rest.
    prompt: bool = false,
    scores: enum { none, last, each } = .each,
    /// Where they go, a line for each row, if not to `Decoder.logits`.
    to: ?[]f32 = null,
    choices: ?*const Choices = null,
    /// Told what happens meanwhile; it was begun with these rows.
    look: ?*Look = null,

    // Only for `Decoder.launch`.
    /// Which rows belong together, in their order, all of them.
    pieces: []const Piece = &.{},
    /// Every row goes through the products of a prompt.
    wide: bool = false,
    few: ?Few = null,

    /// Rows of a prompt that follow each other in one conversation, or tokens
    /// that are each of any.
    pub const Piece = struct { from: usize, count: usize, prompt: bool };
    /// The likeliest words are wanted of the rows from `from` on, of the first
    /// `words` words, those of `ends` apart. `heat`: of each of
    /// these rows, how its words become shares.
    pub const Few = struct { from: usize, words: usize, ends: []const u32, heat: []const Heat };
    /// What the scores of a row are multiplied with before they become shares,
    /// and what its random number is made of: with 0 none is wanted.
    pub const Heat = extern struct { by: f32 = 1, seed: u32 = 0 };
};

pub const Decoder = struct {
    m: *const Model,
    engine: rows.Engine,
    card: *Cards,
    /// Tokens read at once, and layers on the processor.
    batch: usize,
    own: usize,
    plan: Plan,
    /// Keys and values: layer, slot, keys then values, group; and where those
    /// of each layer begin.
    memory: []align(2) u8,
    starts: []usize,
    /// For each slot the end of what was written there since its first place.
    reached: []usize,
    /// For each slot.
    strengths: []Strengths,
    /// A head that guesses gets what some layers are given.
    ahead: ?*@import("head.sig").Head = null,
    /// And so does a drafter.
    drafter: ?*@import("dflash.sig").Drafter = null,
    /// Told what each expert gave, of the layers whose experts are here.
    watched: ?*@import("experts.sig").Scores = null,
    /// Told what goes into the matrices of the layers that are here.
    measured: ?*@import("inputs.sig").Inputs = null,
    /// What the first matrix of an adapter gives, and the second.
    small: []f32,
    large: []f32,

    /// A row of numbers for each token.
    x: []f32,
    normed: []f32,
    q: []f32,
    k: []f32,
    v: []f32,
    mixed: []f32,
    gate: []f32,
    up: []f32,
    /// Cosine and sine of each pair, for every place of the batch; then the
    /// same for layers that see a window.
    turns: [][2]f32,
    scores: []f32,
    /// For experts: what each token gives to each, the rows of one expert,
    /// and the sum of their answers.
    shares: []f32,
    gathered: []f32,
    summed: []f32,
    taken: std.atomic.Value(u32) = .init(0),
    /// A line for each row that was asked for.
    logits: []f32,

    /// `p`: open already.
    pub fn bytesFor(m: *const Model, p: *const Cards, plan: Plan, threads: usize) usize {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const rank, const out = adapted(m);
        const numbers = batch * (2 * m.width + 2 * wide + 2 * narrow + m.innerRoom() + rank + out + @max(m.inner, m.experts) + if (m.experts > 0) 2 * m.width + m.experts else 0) + batchOf(p, plan) * (m.width + 2 * m.head) + threads * scoreRoom(plan.context) + linesOf(plan) * m.vocabulary + plan.slots * adapter.most;
        return memoryOf(m, p, plan) + (ownOf(m, p) + plan.slots) * @sizeOf(usize) + numbers * 4 + (1 + rows.Engine.roomFor(batch, @max(m.width, @max(wide, m.inner)))) * @sizeOf(rows.Engine.Room) + 4096;
    }
    fn shapeOf(m: *const Model, plan: Plan, layer: usize) kept.Shape {
        return .of(plan.kind, m.head, m.groups, placesOf(m, plan, layer));
    }
    fn memoryOf(m: *const Model, p: *const Cards, plan: Plan) usize {
        var all: usize = 0;
        for (0..ownOf(m, p)) |i| all += plan.slots * shapeOf(m, plan, i).slotBytes();
        return all;
    }
    /// How the memory of a layer lies, wherever it is.
    pub fn shape(d: *const Decoder, layer: usize) kept.Shape {
        return shapeOf(d.m, d.plan, layer);
    }
    /// How much of the first `common` places of a slot it can go on from: all
    /// of them, or none when a ring has lost what they are asked for.
    pub fn reusable(d: *const Decoder, slot: usize, common: usize) usize {
        return if (d.goesBack(d.reached[slot], common)) common else 0;
    }
    /// The same of a conversation that was read up to `reached` elsewhere.
    pub fn goesBack(d: *const Decoder, reached: usize, common: usize) bool {
        return stillThere(d.m.window, ringOf(d.m, d.plan) orelse return true, reached, common);
    }
    /// Bytes of the memory of the layers from `first` on, for all slots.
    pub fn cacheBytes(d: *const Decoder, first: usize) usize {
        var all: usize = 0;
        for (first..d.m.layers.len) |i| all += d.plan.slots * d.shape(i).slotBytes();
        return all;
    }
    /// The largest rank and result among the adapters.
    fn adapted(m: *const Model) struct { usize, usize } {
        var rank: usize = 0;
        var out: usize = 0;
        for (m.layers) |*l| inline for (@typeInfo(model.Layer).@"struct".field_names) |name| {
            if (@FieldType(model.Layer, name) == model.Matrix) for (@field(l, name).added) |*a| {
                rank = @max(rank, a.down.out);
                out = @max(out, a.up.out);
            };
        };
        return .{ rank, out };
    }
    fn batchOf(p: *const Cards, plan: Plan) usize {
        return @max(@min(plan.batch, if (p.m != null) @as(usize, card.batch) else batch), linesOf(plan));
    }
    /// How many tokens may be read other than as a prompt.
    pub fn linesOf(plan: Plan) usize {
        return @max(@max(if (plan.said > 0) @max(plan.said, plan.slots) else plan.slots * (1 + plan.ahead), 4), plan.block);
    }
    fn ownOf(m: *const Model, p: *const Cards) usize {
        return if (p.m != null) p.first else m.layers.len;
    }
    fn scoreRoom(context: usize) usize {
        return std.mem.alignForward(usize, context, 8) + 16;
    }

    pub fn open(d: *Decoder, m: *const Model, p: *Cards, pool: *Pool, plan: Plan, space: *Storage) error{WorkspaceFull}!void {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const rank, const out = adapted(m);
        const room = rows.Engine.roomFor(batch, @max(m.width, @max(wide, m.inner)));
        d.* = .{
            .m = m,
            .engine = .{ .pool = pool, .room = try space.take(rows.Engine.Room, room) },
            .card = p,
            .batch = @min(plan.batch, batchOf(p, plan)),
            .own = ownOf(m, p),
            .plan = plan,
            .memory = @alignCast(std.mem.sliceAsBytes(try space.take(f16, memoryOf(m, p, plan) / 2))),
            .starts = try space.take(usize, ownOf(m, p)),
            .reached = try space.take(usize, plan.slots),
            .strengths = try space.take(Strengths, plan.slots),
            .small = try space.take(f32, batch * rank),
            .large = try space.take(f32, batch * out),
            .x = try space.take(f32, batchOf(p, plan) * m.width),
            .normed = try space.take(f32, batch * m.width),
            .q = try space.take(f32, batch * wide),
            .k = try space.take(f32, batch * narrow),
            .v = try space.take(f32, batch * narrow),
            .mixed = try space.take(f32, batch * @max(wide, m.width)),
            .gate = try space.take(f32, batch * m.innerRoom()),
            .up = try space.take(f32, batch * @max(m.inner, m.experts)),
            .turns = try space.take([2]f32, batchOf(p, plan) * m.head),
            .scores = try space.take(f32, (pool.helpers + 1) * scoreRoom(plan.context)),
            .shares = try space.take(f32, batch * m.experts),
            .gathered = try space.take(f32, if (m.experts > 0) batch * m.width else 0),
            .summed = try space.take(f32, if (m.experts > 0) batch * m.width else 0),
            .logits = try space.take(f32, linesOf(plan) * m.vocabulary),
        };
        @memset(d.strengths, @splat(0));
        @memset(d.reached, 0);
        var at: usize = 0;
        for (d.starts, 0..) |*to, i| {
            to.* = at;
            at += plan.slots * shapeOf(m, plan, i).slotBytes();
        }
    }

    /// The rows of numbers that stand for words.
    pub fn words(d: *const Decoder, tokens: []const u32, out: []f32) void {
        const m = d.m;
        // The types were checked when the file was opened.
        for (tokens, 0..) |t, i| exported.quantize.decodeRow(m.words.type, m.words.row(t), out[i * m.width ..][0..m.width]) catch unreachable;
        if (m.word_gain != 1) for (out[0 .. tokens.len * m.width]) |*x| {
            x.* *= m.word_gain;
        };
        if (m.family.normed_words) for (0..tokens.len) |i| {
            const row = out[i * m.width ..][0..m.width];
            const r: f32 = @floatCast(1 / @sqrt(matrix.sumProduct(row, row) / @as(f64, @floatFromInt(row.len)) + m.eps));
            for (row) |*x| x.* *= r;
        };
    }
    /// `stop` is asked before each layer.
    pub fn read(d: *Decoder, ask: Ask, stop: anytype) (error{Cancelled} || card.Error)!void {
        const m = d.m;
        const n = ask.tokens.len;
        const half = m.turns[0].len;
        const line = @max(d.batch, linesOf(d.plan));
        std.debug.assert(n > 0 and n == ask.rows.len and n <= if (ask.prompt) d.batch else linesOf(d.plan));
        // Whole blocks: what they see is all there.
        std.debug.assert(n % d.plan.block == 0 and ask.rows[0].place % d.plan.block == 0);
        d.reach(ask.rows);
        if (ask.heard) |all| @memcpy(d.x[0 .. n * m.width], all) else d.words(ask.tokens, d.x);
        d.turnRows(0, ask.rows);
        const scored = ask.to orelse d.logits;
        var from: usize = 0;
        while (from < n) : (from += batch) {
            const some: Some = .{ .d = d, .rows = ask.rows[from..@min(n, from + batch)], .turns = d.turns[from * half ..], .line = line * half, .x = d.x[from * m.width ..], .choices = ask.choices, .look = ask.look };
            for (m.layers[0..d.own], 0..) |*l, index| {
                if (stop.now()) return error.Cancelled;
                if (d.ahead) |h| if (h.taps.wants(index)) {
                    var taps = h.taps;
                    taps.out = taps.out[from * taps.from.len * m.width ..];
                    taps.keep(index, d.x[from * m.width ..][0 .. some.rows.len * m.width], m.width);
                };
                if (d.drafter) |x| if (x.tapOf(index)) |tap| x.take(tap, from, d.x[from * m.width ..][0 .. some.rows.len * m.width]);
                some.layer(l, index);
            }
            if (d.card.m != null or ask.scores == .none or (ask.scores == .last and from + batch < n)) continue;
            const first = if (ask.scores == .last) some.rows.len - 1 else 0;
            if (ask.look) |l| l.at(m.layers.len, .word);
            some.normAll(m.norm);
            d.engine.product(&m.out, some.rows.len - first, d.normed[first * m.width ..], &.{}, scored[if (ask.scores == .last) 0 else from * m.vocabulary..]);
        }
        if (ask.look) |l| l.at(0, .away);
        if (d.card.m != null) try d.card.read(d.x[0 .. n * m.width], d.turns, line, ask, d.strengths, Host{ .d = d, .ask = ask }, if (d.ahead) |h| &h.taps else null, stop, scored);
        if (d.ahead) |h| h.saw(ask.rows);
        // (the last card sees to it when there is one)
        if (d.card.m == null) if (d.drafter) |x| try x.feed(ask.rows);
        const lines: usize = switch (ask.scores) {
            .none => 0,
            .last => 1,
            .each => n,
        };
        d.gained(scored[0 .. lines * m.vocabulary]);
    }
    /// The model's own factor and limit of the scores.
    pub fn gained(d: *const Decoder, scores: []f32) void {
        const m = d.m;
        if (m.out_gain != 1) for (scores) |*x| {
            x.* *= m.out_gain;
        };
        if (m.out_cap != 0) for (scores) |*x| {
            x.* = rows.capped(x.*, m.out_cap);
        };
    }
    /// How far the tokens from row `from` on turn, by their places.
    /// How far these rows go in their conversations.
    fn reach(d: *Decoder, all: []const Row) void {
        for (all) |row| {
            const reached = &d.reached[row.slot];
            reached.* = if (row.place == 0) 1 else @max(reached.*, row.place + 1);
        }
    }
    fn turnRows(d: *Decoder, from: usize, places: []const Row) void {
        const m = d.m;
        const half = m.turns[0].len;
        const line = @max(d.batch, linesOf(d.plan));
        for (m.turns, 0..) |speeds, which| for (places, from..) |row, i| for (d.turns[(which * line + i) * half ..][0..half], speeds) |*to, speed| {
            const a = @as(f64, @floatFromInt(row.place)) * speed;
            to.* = .{ @floatCast(@cos(a) * m.turn_gain), @floatCast(@sin(a) * m.turn_gain) };
        };
    }

    // Many conversations at once. A pass is laid out and launched, and while
    // the card works on it the rows of the next can be laid out and the words
    // of the last be written: only then `takeFew` waits for it.

    /// Whether `launch` can be used: all of the model is on cards that have
    /// whole layers.
    pub fn serves(d: *const Decoder) bool {
        return d.plan.serve and d.card.m != null and d.own == 0 and d.plan.experts_here == 0 and !d.card.each_layer and d.ahead == null and d.plan.block == 1;
    }
    /// Rows of one pass, at most, all kinds together.
    pub fn mostRows(d: *const Decoder) usize {
        return @max(d.batch, linesOf(d.plan));
    }
    /// Puts the words of some rows, and how far they turn, where `launch`
    /// takes them from.
    pub fn lay(d: *Decoder, from: usize, tokens: []const u32, places: []const Row) void {
        std.debug.assert(tokens.len == places.len and from + tokens.len <= d.mostRows());
        const all: Laid = .{ .d = d, .from = from, .tokens = tokens, .places = places };
        d.engine.pool.each((tokens.len + Laid.step - 1) / Laid.step, &all);
    }
    const Laid = struct {
        const step = 8;
        d: *Decoder,
        from: usize,
        tokens: []const u32,
        places: []const Row,
        pub fn run(l: *const Laid, part: usize) void {
            const first = part * step;
            const end = @min(l.tokens.len, first + step);
            l.d.words(l.tokens[first..end], l.d.x[(l.from + first) * l.d.m.width ..]);
            l.d.turnRows(l.from + first, l.places[first..end]);
        }
    };
    /// Starts a pass over rows that were laid out, and does not wait for it.
    /// The one before must be over. The places before those of a row must have
    /// been read, or stand in the same pass.
    pub fn launch(d: *Decoder, ask: Ask) card.Error!void {
        const n = ask.rows.len;
        std.debug.assert(d.serves() and n > 0 and n <= d.mostRows() and ask.pieces.len > 0 and ask.few != null);
        d.reach(ask.rows);
        d.card.read(d.x[0 .. n * d.m.width], d.turns, d.mostRows(), ask, d.strengths, Host{ .d = d, .ask = ask }, null, Always{}, &.{}) catch |err| switch (err) {
            error.Cancelled => unreachable,
            else => |e| return e,
        };
    }
    const Always = struct {
        pub fn now(_: Always) bool {
            return false;
        }
    };
    /// Waits for the pass: the likeliest words of its rows, with the model's
    /// factor and limit.
    pub fn takeFew(d: *Decoder, to: []Line) card.Error!void {
        try d.card.takeFew(to);
        for (to) |*x| {
            d.gained(x.values[0..@min(x.count, x.values.len)]);
            d.gained(&x.ends);
            d.gained((&x.most)[0..1]);
            d.gained((&x.left)[0..1]);
        }
    }
    /// All scores of one of these rows, before the next pass is launched.
    pub fn takeScores(d: *Decoder, row: usize, to: []f32) card.Error!void {
        try d.card.takeScores(row, to);
        d.gained(to);
    }
    /// Whether there is memory for the first `end` places of a conversation.
    pub fn fits(d: *const Decoder, slot: usize, end: usize) bool {
        return d.card.fits(slot, end);
    }
    /// Before places up to `end` are read.
    pub fn grow(d: *Decoder, slot: usize, end: usize) card.Error!void {
        try d.card.grow(slot, end);
    }
    /// What is behind the first `end` places is for others.
    pub fn shrink(d: *Decoder, slot: usize, end: usize) card.Error!void {
        try d.card.shrink(slot, end);
    }
    /// The places from `first` to `end` of one conversation become those of
    /// another as well.
    pub fn copy(d: *Decoder, from: usize, to: usize, first: usize, end: usize) card.Error!void {
        std.debug.assert(d.own == 0 and from != to);
        try d.card.copy(from, to, first, end);
        d.reached[to] = @max(d.reached[to], d.reached[from]);
    }
    /// The scores of all words for a few rows that went through a norm
    /// already: the last matrix and what the header says of it.
    pub fn wordsOf(d: *Decoder, n: usize, x: []const f32, to: []f32) card.Error!void {
        const m = d.m;
        if (d.card.m != null) try d.card.wordsOf(n, x, to) else d.engine.product(&m.out, n, x[0 .. n * m.width], &.{}, to[0 .. n * m.vocabulary]);
        if (m.out_gain != 1) for (to[0 .. n * m.vocabulary]) |*v| {
            v.* *= m.out_gain;
        };
    }
    /// Whether the processor multiplies with this matrix of a layer.
    pub fn needs(d: *const Decoder, layer: usize, comptime name: []const u8) bool {
        return layer < d.own or (model.ofExperts(name) and expertsHere(d.m, d.plan, layer));
    }
    /// What the card asks for when it does not have a layer's experts.
    const Host = struct {
        d: *Decoder,
        ask: Ask,
        /// `x`: rows after the norm, and then what the experts gave them.
        pub fn experts(h: Host, layer: usize, x: []f32) void {
            const width = h.d.m.width;
            var from: usize = 0;
            while (from < x.len) : (from += batch * width) {
                const some = x[from..@min(x.len, from + batch * width)];
                @memcpy(h.d.normed[0..some.len], some);
                h.d.toExperts(layer, h.ask.rows[from / width ..][0 .. some.len / width], h.ask.choices, h.ask.look);
                if (h.ask.look) |l| l.at(0, .away);
                @memcpy(some, h.d.normed[0..some.len]);
            }
        }
    };

    fn remembered(d: *const Decoder, layer: usize, slot: usize, group: usize) kept.Group {
        const form = d.shape(layer);
        const size = form.groupBytes();
        return .{ .shape = form, .bytes = @alignCast(d.memory[d.starts[layer] + (slot * 2 * d.m.groups + group) * size ..][0..size]) };
    }
    /// Bytes of a group's memory of any layer, keys counted before values.
    pub fn take(d: *Decoder, layer: usize, slot: usize, group: usize, at: usize, to: []u8) card.Error!void {
        if (layer >= d.own) return d.card.take(layer, slot, group, at, to);
        @memcpy(to, d.remembered(layer, slot, group).bytes[at..][0..to.len]);
    }
    pub fn put(d: *Decoder, layer: usize, slot: usize, group: usize, at: usize, from: []const u8) card.Error!void {
        if (layer >= d.own) return d.card.put(layer, slot, group, at, from);
        @memcpy(d.remembered(layer, slot, group).bytes[at..][0..from.len], from);
    }

    /// Each of the rows in `normed` goes to the few experts its router
    /// likes most, and is replaced by their answers, by their shares. Rows of
    /// one expert go together.
    fn toExperts(d: *Decoder, layer: usize, places: []const Row, choices: ?*const Choices, look: ?*Look) void {
        const m = d.m;
        const l = &m.layers[layer];
        const count = places.len;
        const width = m.width;
        const inner = l.down.in;
        const scores = d.up[0 .. count * m.experts];
        if (look) |to| to.at(layer, .pick);
        const seen = if (look) |to| (if (to.whole) to else null) else null;
        d.engine.product(&l.router, count, d.normed[0 .. count * width], &.{}, scores);
        for (0..count) |i| {
            const row = scores[i * m.experts ..][0..m.experts];
            var chosen: [model.most_experts]f32 = @splat(0);
            var sum: f32 = 0;
            var most: f32 = 0;
            const list = if (choices) |c| c.of(layer, places[i].place) else null;
            if (seen) |to| to.votes(layer, i, row);
            for (0..m.experts_used) |k| {
                const best = if (choices != null and choices.?.given) list.?[k] else std.mem.findMax(f32, row);
                if (list) |to| to[k] = @intCast(best);
                if (seen) |to| to.choice(layer, i, k, best);
                if (k == 0) most = row[best];
                chosen[best] = @exp(row[best] - most);
                sum += chosen[best];
                row[best] = -std.math.inf(f32);
            }
            if (m.family.shared) for (row) |x| {
                sum += @exp(x - most);
            };
            for (row, chosen[0..m.experts]) |*to, x| to.* = x / sum;
            if (seen) |to| to.split(layer, i, row);
        }
        if (look) |to| to.at(layer, .experts);
        if (d.measured) |to| to.add(layer, .all, 0, count, d.normed[0 .. count * width]);
        const shares = d.shares[0 .. count * m.experts];
        @memcpy(shares, scores);
        const all = d.summed[0 .. count * width];
        @memset(all, 0);
        for (0..m.experts) |e| {
            var list: [batch]usize = undefined;
            var n: usize = 0;
            for (0..count) |i| if (shares[i * m.experts + e] > 0) {
                @memcpy(d.gathered[n * width ..][0..width], d.normed[i * width ..][0..width]);
                list[n] = i;
                n += 1;
            };
            if (n == 0) continue;
            const x = d.gathered[0 .. n * width];
            d.engine.product(&l.gate.some(e * inner, inner), n, x, &.{}, d.gate);
            d.engine.product(&l.up.some(e * inner, inner), n, x, &.{}, d.up);
            const bend: Bend = .{ .d = d, .inner = inner };
            for (0..n) |i| bend.run(i);
            if (d.measured) |to| {
                to.add(layer, .forward, e, n, x);
                to.add(layer, .down, e, n, d.gate[0 .. n * inner]);
            }
            d.engine.product(&l.down.some(e * width, width), n, d.gate, &.{}, d.gathered);
            if (d.watched) |to| for (list[0..n], 0..) |i, k| to.add(layer, e, shares[i * m.experts + e], d.gathered[k * width ..][0..width]);
            for (list[0..n], 0..) |i, k| matrix.add(all[i * width ..][0..width], d.gathered[k * width ..][0..width], shares[i * m.experts + e]);
        }
        if (l.shared_router.out > 0) {
            const x = d.normed[0..all.len];
            d.engine.product(&l.shared_gate, count, x, &.{}, d.gate);
            d.engine.product(&l.shared_up, count, x, &.{}, d.up);
            const bend: Bend = .{ .d = d, .inner = l.shared_down.in };
            d.engine.pool.each(count, &bend);
            if (d.measured) |to| to.add(layer, .shared_down, 0, count, d.gate[0 .. count * l.shared_down.in]);
            d.engine.product(&l.shared_down, count, d.gate, &.{}, d.gathered);
            d.engine.product(&l.shared_router, count, x, &.{}, d.up);
            if (seen) |to| for (d.up[0..count], 0..) |much, i| to.alone(layer, i, 1 / (1 + @exp(-much)));
            for (d.up[0..count], 0..) |much, i| matrix.add(all[i * width ..][0..width], d.gathered[i * width ..][0..width], 1 / (1 + @exp(-much)));
        }
        @memcpy(d.normed[0..all.len], all);
    }

    /// Tokens that the processor takes through its layers together.
    const Some = struct {
        d: *Decoder,
        rows: []const Row,
        /// Of the first of them; the second kind of layers has its own this
        /// much later.
        turns: [][2]f32,
        line: usize,
        x: []f32,
        choices: ?*const Choices,
        look: ?*Look,

        fn layer(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const normed = d.normed[0 .. n * m.width];
            if (s.look) |to| to.at(index, .look_back);
            s.normAll(l.attention_norm);
            if (d.measured) |to| to.add(index, .attention, 0, n, normed);
            s.product(&l.q, normed, l.q_bias, d.q);
            s.product(&l.k, normed, l.k_bias, d.k);
            s.product(&l.v, normed, l.v_bias, d.v);
            if (m.family.norms_after and l.q_norm.len > 0) for (0..n) |i| {
                const q = d.q[i * l.q_norm.len ..][0..l.q_norm.len];
                const k = d.k[i * l.k_norm.len ..][0..l.k_norm.len];
                matrix.norm(q, l.q_norm, m.eps, q);
                matrix.norm(k, l.k_norm, m.eps, k);
            };
            const keep: Keep = .{ .s = s, .l = l, .index = index };
            d.engine.pool.each(m.heads + m.groups, &keep);
            const attend: Attend = .{ .s = s, .index = index };
            d.engine.pool.each(m.heads * ((n + Attend.step - 1) / Attend.step), &attend);
            if (l.attention_gate.out > 0) {
                s.product(&l.attention_gate, normed, &.{}, d.gate);
                for (d.mixed[0 .. n * l.o.in], d.gate[0 .. n * l.o.in]) |*x, g| x.* *= 1 / (1 + @exp(-g));
            }
            if (d.measured) |to| to.add(index, .heads, 0, n, d.mixed[0 .. n * l.o.in]);
            s.product(&l.o, d.mixed, l.o_bias, d.normed);
            s.addNormed(l.after_attention);

            if (s.look) |to| to.at(index, if (l.router.out > 0) .pick else .work);
            s.normAll(l.forward_norm);
            if (l.router.out > 0) {
                d.toExperts(index, s.rows, s.choices, s.look);
            } else {
                s.product(&l.gate, normed, &.{}, d.gate);
                s.product(&l.up, normed, &.{}, d.up);
                const bend: Bend = .{ .d = d, .inner = m.inner };
                d.engine.pool.each(n, &bend);
                if (d.measured) |to| {
                    to.add(index, .forward, 0, n, normed);
                    to.add(index, .down, 0, n, d.gate[0 .. n * l.down.in]);
                }
                s.product(&l.down, d.gate, &.{}, d.normed);
            }
            s.addNormed(l.after_forward);
            if (s.look) |to| {
                to.at(index, .watching);
                if (!to.whole) return;
                to.strengths(index, s.x);
                const backs: Look.Backs = .{ .l = to, .d = d, .layer = index, .rows = s.rows };
                d.engine.pool.each(n, &backs);
                to.known[index].backs = true;
            }
        }
        /// With what the adapters add for each row's conversation.
        fn product(s: *const Some, w: *const model.Matrix, x: []const f32, bias: []const f32, out: []f32) void {
            const d = s.d;
            const n = s.rows.len;
            d.engine.product(w, n, x, bias, out);
            for (w.added) |*a| {
                const rank = a.down.out;
                for (s.rows) |row| {
                    if (d.strengths[row.slot][a.adapter] != 0) break;
                } else continue;
                d.engine.product(&a.down, n, x, &.{}, d.small);
                for (s.rows, 0..) |row, i| for (d.small[i * rank ..][0..rank]) |*v| {
                    v.* *= a.scale * d.strengths[row.slot][a.adapter];
                };
                d.engine.product(&a.up, n, d.small, &.{}, d.large);
                for (s.rows, 0..) |row, i| if (d.strengths[row.slot][a.adapter] != 0) matrix.add(out[i * w.out ..][0..w.out], d.large[i * w.out ..][0..w.out], 1);
            }
        }
        /// What a part of the layer gave goes to what stood before.
        fn addNormed(s: *const Some, gain: []const f32) void {
            const m = s.d.m;
            for (0..s.rows.len) |i| {
                const row = s.d.normed[i * m.width ..][0..m.width];
                if (gain.len > 0) matrix.norm(row, gain, m.after_eps, row);
                matrix.add(s.x[i * m.width ..][0..m.width], row, m.part_gain);
            }
        }
        fn normAll(s: *const Some, gain: []const f32) void {
            const width = s.d.m.width;
            if (gain.len == 0) return @memcpy(s.d.normed[0 .. s.rows.len * width], s.x[0 .. s.rows.len * width]);
            for (0..s.rows.len) |i| matrix.norm(s.x[i * width ..][0..width], gain, s.d.m.eps, s.d.normed[i * width ..][0..width]);
        }
        fn turn(s: *const Some, i: usize, index: usize, x: []f32) void {
            if (s.d.m.still(index)) return;
            const near = s.d.m.near(index);
            const half = s.d.m.turns[0].len;
            const t = s.turns[@intFromBool(near) * s.line + i * half ..][0..half];
            switch (s.d.m.family.turn) {
                .neighbours => for (t, 0..) |cs, p| {
                    const a = x[2 * p];
                    const b = x[2 * p + 1];
                    x[2 * p] = a * cs[0] - b * cs[1];
                    x[2 * p + 1] = a * cs[1] + b * cs[0];
                },
                .halves => for (t, x[0..half], x[half..][0..half]) |cs, *a, *b| {
                    const old = a.*;
                    a.* = old * cs[0] - b.* * cs[1];
                    b.* = old * cs[1] + b.* * cs[0];
                },
            }
        }
    };
    /// Turns the questions and keys, and puts keys and values into memory.
    const Keep = struct {
        s: *const Some,
        l: *const model.Layer,
        index: usize,
        pub fn run(keep: *const Keep, part: usize) void {
            const s = keep.s;
            const d = s.d;
            const m = d.m;
            const h = m.head;
            for (0..s.rows.len) |i| {
                if (part < m.heads) {
                    const q = d.q[(i * m.heads + part) * h ..][0..h];
                    if (!m.family.norms_after and keep.l.q_norm.len > 0) matrix.norm(q, keep.l.q_norm, m.eps, q);
                    s.turn(i, keep.index, q);
                    continue;
                }
                const g = part - m.heads;
                const k = d.k[(i * m.groups + g) * h ..][0..h];
                if (!m.family.norms_after and keep.l.k_norm.len > 0) matrix.norm(k, keep.l.k_norm, m.eps, k);
                s.turn(i, keep.index, k);
                const row = s.rows[i];
                d.remembered(keep.index, row.slot, g).put(row.place, k);
                d.remembered(keep.index, row.slot, m.groups + g).put(row.place, d.v[(i * m.groups + g) * h ..][0..h]);
            }
        }
    };
    /// One of as many rooms for scores as there are threads.
    fn takeRoom(d: *Decoder) u5 {
        var room: u5 = 0;
        while (d.taken.bitSet(room, .acquire) == 1) room = @intCast((@as(usize, room) + 1) % (d.engine.pool.helpers + 1));
        return room;
    }
    const Attend = struct {
        /// Tokens of one part.
        const step = 8;
        s: *const Some,
        index: usize,
        pub fn run(a: *const Attend, part: usize) void {
            const s = a.s;
            const d = s.d;
            const m = d.m;
            const h = m.head;
            const head = part % m.heads;
            const first = part / m.heads * step;
            const g = head / (m.heads / m.groups);
            const room = d.takeRoom();
            defer _ = d.taken.bitReset(room, .release);
            const scores = d.scores[room * scoreRoom(d.plan.context) ..][0..scoreRoom(d.plan.context)];
            for (first..@min(first + step, s.rows.len)) |i| {
                // The places it sees: all to the end of its block, or a window.
                const own = s.rows[i].place + 1;
                const seen = ((own - 1) | @as(u32, @intCast(d.plan.block - 1))) + 1;
                const keys = d.remembered(a.index, s.rows[i].slot, g);
                const values = d.remembered(a.index, s.rows[i].slot, m.groups + g);
                const lost = if (m.near(a.index)) own -| m.window else 0;
                const q = d.q[(i * m.heads + head) * h ..][0..h];
                for (scores[lost..seen], lost..) |*to, p| to.* = rows.capped(keys.dot(p, q) * m.score_scale, m.attention_cap);
                _ = matrix.softmax(scores[lost..seen]);
                const out = d.mixed[(i * m.heads + head) * h ..][0..h];
                @memset(out, 0);
                for (scores[lost..seen], lost..) |w, p| values.add(p, out, w);
            }
        }
    };
    /// The mean over the heads of the shares that `Attend` gave each place up
    /// to that of row `i`, whose questions still stand in `q`.
    pub fn sharesOf(d: *Decoder, layer: usize, row: Row, i: usize, to: []f32) void {
        const m = d.m;
        const h = m.head;
        @memset(to, 0);
        const lost = if (m.near(layer)) to.len -| m.window else 0;
        const room = d.takeRoom();
        defer _ = d.taken.bitReset(room, .release);
        const scores = d.scores[room * scoreRoom(d.plan.context) ..][0..scoreRoom(d.plan.context)];
        for (0..m.heads) |head| {
            const keys = d.remembered(layer, row.slot, head / (m.heads / m.groups));
            const q = d.q[(i * m.heads + head) * h ..][0..h];
            for (scores[lost..to.len], lost..) |*x, p| x.* = rows.capped(keys.dot(p, q) * m.score_scale, m.attention_cap);
            _ = matrix.softmax(scores[lost..to.len]);
            matrix.add(to[lost..], scores[lost..to.len], 1 / @as(f32, @floatFromInt(m.heads)));
        }
    }
    const Bend = struct {
        d: *Decoder,
        inner: usize,
        pub fn run(s: *const Bend, i: usize) void {
            const n = s.inner;
            const g = s.d.gate[i * n ..][0..n];
            const up = s.d.up[i * n ..][0..n];
            switch (s.d.m.family.bend) {
                .silu => matrix.gate(g, up, g),
                .gelu => for (g, up) |*x, u| {
                    x.* = rows.gelu(x.*) * u;
                },
            }
        }
    };
};
