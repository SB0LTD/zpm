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
const states = @import("states.sig");
const streams = @import("streams.sig");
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
    batch: usize = card.batch,
    /// Tokens of an answer that are guessed at once.
    ahead: usize = 0,
    /// The experts of this many of the first layers stay with the processor,
    /// also when the rest of the layer is on the card.
    experts_here: usize = 0,
    /// Tokens of a block, a power of two up to `blocks.most`: a token sees all
    /// of its block and what is before it. 1: it sees none after itself.
    block: usize = 1,
};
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
    /// Time, row and column of each token where a conversation has pictures;
    /// null: each turns by its place alone. See `Decoder.sections`.
    spots: ?[]const [3]i32 = null,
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
    /// What each token takes out of the table of word pairs. `read` fills
    /// this in for the card.
    grams: []const f32 = &.{},
};

pub const Decoder = struct {
    m: *const Model,
    engine: rows.Engine,
    card: *Cards,
    /// Tokens read at once, and layers on the processor.
    batch: usize,
    own: usize,
    plan: Plan,
    shape: kept.Shape,
    /// Keys and values: layer, slot, keys then values, group.
    memory: []align(2) u8,
    /// The pools of the index (streams.sig) of the layers that look back and
    /// are here: layer, slot, pool, number.
    pools: []f32,
    /// Of the layers with a state that are here: layer, slot (states.sig);
    /// copies of those of all layers: slot, room, layer; and where each
    /// slot's states stand.
    states: []f32,
    copies: []f32,
    stands: []states.Stand,
    /// For each slot.
    strengths: []Strengths,
    /// A head that guesses gets what some layers are given.
    ahead: ?*@import("head.sig").Head = null,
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
    /// What questions and gates came as, or what goes into a state: as it
    /// came and after the short sum. Then what gates and steers it.
    fused: []f32,
    summed_up: []f32,
    zed: []f32,
    steer: []f32,
    gate: []f32,
    up: []f32,
    /// Cosine and sine of each pair, for every place of the batch; then the
    /// same for layers that see a window.
    turns: [][2]f32,
    /// How many pairs of a head turn by the time, the row and the column of a
    /// token (Qwen3.5); they take turns. 0: all by the time.
    sections: [3]usize = @splat(0),
    scores: []f32,
    /// For experts: what each token gives to each, the rows of one expert,
    /// and the sum of their answers.
    shares: []f32,
    gathered: []f32,
    summed: []f32,
    /// For streams (streams.sig): them after their norms, what opens each of
    /// their numbers, what lies between the two matrices, and how much each
    /// gets of what a part gave.
    streamed: []f32,
    opened: []f32,
    low: []f32,
    narrow: []f32,
    spreads: []f32,
    /// Rows of the table of word pairs that the tokens ask for, and what
    /// stands there.
    gram_rows: []u64,
    grams: []f32,
    /// The index: keys, queries, and the pools that each row sees, when it
    /// does not see all.
    index_keys: []f32,
    index_asks: []f32,
    picks: []u32,
    taken: std.atomic.Value(u32) = .init(0),
    /// A line for each row that was asked for.
    logits: []f32,

    /// `p`: open already.
    pub fn bytesFor(m: *const Model, p: *const Cards, plan: Plan, threads: usize) usize {
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const rank, const out = adapted(m);
        const room = roomsOf(m);
        const held = plan.slots * (m.statesOf(0, ownOf(m, p)) + states.most_marks * m.statesOf(0, m.layers.len) + m.countOf(0, ownOf(m, p), false) * poolNumbers(m, plan)) + streamRoom(m, p, plan);
        const numbers = held + batch * (room.fused + room.summed + room.zed + room.steer + 2 * m.width + wide + room.mixed + 2 * narrow + m.inner + rank + out + @max(m.inner, m.experts) + if (m.experts > 0) 2 * m.width + m.experts else 0) + batchOf(p, plan) * (m.width + 2 * m.head) + threads * scoreRoom(plan.context) + linesOf(plan) * m.vocabulary + plan.slots * adapter.most;
        return m.countOf(0, ownOf(m, p), false) * plan.slots * shapeOf(m, plan).slotBytes() + numbers * 4 + (1 + rows.Engine.roomFor(batch, m.widest())) * @sizeOf(rows.Engine.Room) + plan.slots * @sizeOf(states.Stand) + 8192;
    }
    /// Numbers for each token in the rooms that not every model needs.
    fn roomsOf(m: *const Model) struct { mixed: usize, fused: usize, summed: usize, zed: usize, steer: usize } {
        const wide = m.heads * m.head;
        return .{
            .mixed = @max(@max(wide, m.width), m.delta.out()),
            .fused = if (m.family.stateful) @max(2 * wide, m.delta.mixed()) else 0,
            .summed = m.delta.mixed(),
            .zed = m.delta.out(),
            .steer = 2 * m.delta.values,
        };
    }
    /// Of one layer's index in one conversation.
    fn poolNumbers(m: *const Model, plan: Plan) usize {
        return m.index.poolsOf(plan.context) * m.index.size;
    }
    /// Numbers (of four bytes) of the rooms for streams, the table and the
    /// index.
    fn streamRoom(m: *const Model, p: *const Cards, plan: Plan) usize {
        if (m.streams == 1) return 0;
        const x = m.index;
        return batch * (2 * m.span() + 2 * m.rank + 2 * m.streams + (x.heads + 1) * x.size + x.top) +
            batchOf(p, plan) * (m.grams.in() + 2 * 2 * m.grams.each + m.span() - m.width);
    }
    fn shapeOf(m: *const Model, plan: Plan) kept.Shape {
        return .of(plan.kind, m.head, m.groups, plan.context);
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
        return @max(@max(plan.slots * (1 + plan.ahead), 4), plan.block);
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
        const shape = shapeOf(m, plan);
        const room = rows.Engine.roomFor(batch, m.widest());
        const own = ownOf(m, p);
        const each = roomsOf(m);
        d.* = .{
            .m = m,
            .engine = .{ .pool = pool, .room = try space.take(rows.Engine.Room, room) },
            .card = p,
            .batch = @min(plan.batch, batchOf(p, plan)),
            .own = own,
            .plan = plan,
            .shape = shape,
            .memory = @alignCast(std.mem.sliceAsBytes(try space.take(f16, m.countOf(0, own, false) * plan.slots * shape.slotBytes() / 2))),
            .pools = try space.take(f32, m.countOf(0, own, false) * plan.slots * poolNumbers(m, plan)),
            .states = try space.take(f32, m.statesOf(0, own) * plan.slots),
            .copies = try space.take(f32, m.statesOf(0, m.layers.len) * plan.slots * states.most_marks),
            .stands = try space.take(states.Stand, plan.slots),
            .strengths = try space.take(Strengths, plan.slots),
            .small = try space.take(f32, batch * rank),
            .large = try space.take(f32, batch * out),
            .x = try space.take(f32, batchOf(p, plan) * m.span()),
            .normed = try space.take(f32, batch * m.width),
            .q = try space.take(f32, batch * wide),
            .k = try space.take(f32, batch * narrow),
            .v = try space.take(f32, batch * narrow),
            .mixed = try space.take(f32, batch * each.mixed),
            .fused = try space.take(f32, batch * each.fused),
            .summed_up = try space.take(f32, batch * each.summed),
            .zed = try space.take(f32, batch * each.zed),
            .steer = try space.take(f32, batch * each.steer),
            .gate = try space.take(f32, batch * m.inner),
            .up = try space.take(f32, batch * @max(m.inner, m.experts)),
            .turns = try space.take([2]f32, batchOf(p, plan) * m.head),
            .scores = try space.take(f32, (pool.helpers + 1) * scoreRoom(plan.context)),
            .shares = try space.take(f32, batch * m.experts),
            .gathered = try space.take(f32, if (m.experts > 0) batch * m.width else 0),
            .summed = try space.take(f32, if (m.experts > 0) batch * m.width else 0),
            .streamed = try space.take(f32, if (m.streams > 1) batch * m.span() else 0),
            .opened = try space.take(f32, if (m.streams > 1) batch * m.span() else 0),
            .low = try space.take(f32, if (m.streams > 1) batch * (m.rank + m.streams) else 0),
            .narrow = try space.take(f32, batch * m.rank),
            .spreads = try space.take(f32, if (m.streams > 1) batch * m.streams else 0),
            .gram_rows = try space.take(u64, batchOf(p, plan) * 2 * m.grams.each),
            .grams = try space.take(f32, batchOf(p, plan) * m.grams.in()),
            .index_keys = try space.take(f32, batch * m.index.size),
            .index_asks = try space.take(f32, batch * m.index.heads * m.index.size),
            .picks = try space.take(u32, batch * m.index.top),
            .logits = try space.take(f32, linesOf(plan) * m.vocabulary),
        };
        @memset(d.strengths, @splat(0));
        @memset(d.stands, .{});
    }

    // ── States ──────────────────────────────────────────────────────────

    /// That of one layer that is here, in one conversation.
    fn stateOf(d: *const Decoder, layer: usize, slot: usize) []f32 {
        const size = d.m.stateSize(layer);
        return d.states[d.m.statesOf(0, layer) * d.plan.slots + slot * size ..][0..size];
    }
    fn copyOf(d: *const Decoder, slot: usize, room: usize, layer: usize) []f32 {
        return d.copies[(slot * states.most_marks + room) * d.m.statesOf(0, d.m.layers.len) + d.m.statesOf(0, layer) ..][0..d.m.stateSize(layer)];
    }
    /// The index of one layer that is here and looks back.
    fn poolsOf(d: *const Decoder, layer: usize, slot: usize) []f32 {
        const size = poolNumbers(d.m, d.plan);
        return d.pools[(d.m.order[layer] * d.plan.slots + slot) * size ..][0..size];
    }
    /// Numbers of the pools from `at` on, for the disk and back. Like keys
    /// they need no copies: those behind a place are written again.
    pub fn takePools(d: *Decoder, layer: usize, slot: usize, at: usize, to: []f32) card.Error!void {
        if (layer >= d.own) return d.card.takePools(layer, slot, at, to);
        @memcpy(to, d.poolsOf(layer, slot)[at..][0..to.len]);
    }
    pub fn putPools(d: *Decoder, layer: usize, slot: usize, at: usize, from: []const f32) card.Error!void {
        if (layer >= d.own) return d.card.putPools(layer, slot, at, from);
        @memcpy(d.poolsOf(layer, slot)[at..][0..from.len], from);
    }
    fn takeState(d: *Decoder, layer: usize, slot: usize, to: []f32) card.Error!void {
        if (layer >= d.own) return d.card.takeState(layer, slot, std.mem.sliceAsBytes(to));
        @memcpy(to, d.stateOf(layer, slot));
    }
    fn putState(d: *Decoder, layer: usize, slot: usize, from: []const f32) card.Error!void {
        if (layer >= d.own) return d.card.putState(layer, slot, std.mem.sliceAsBytes(from));
        @memcpy(d.stateOf(layer, slot), from);
    }
    /// Keeps a copy of a conversation's states as they stand, so that
    /// `goBack` can come back to this place. Nothing when there are none.
    pub fn mark(d: *Decoder, slot: usize) card.Error!void {
        const stand = &d.stands[slot];
        if (!d.m.stateful() or stand.broken or stand.at == 0) return;
        if (stand.marks.last()) |x| if (x.place == stand.at) return;
        const room = stand.marks.add(stand.at);
        stand.kept[room] = stand.before;
        for (0..d.m.layers.len) |layer| if (d.m.stateSize(layer) > 0) d.takeState(layer, slot, d.copyOf(slot, room, layer)) catch |err| {
            stand.marks.count -= 1;
            return err;
        };
    }
    /// Brings a conversation to `place`, or before it when its states can not
    /// stand there, and says from which place on it has to be read again.
    /// Whoever goes on elsewhere than where he stopped asks this first.
    pub fn goBack(d: *Decoder, slot: usize, place: usize) usize {
        if (!d.m.stateful()) return place;
        const stand = &d.stands[slot];
        if (!stand.broken and stand.at <= place) return stand.at;
        stand.marks.cut(place);
        if (stand.marks.last()) |x| {
            stand.broken = true;
            stand.at = x.place;
            stand.before = stand.kept[x.room];
            for (0..d.m.layers.len) |layer| {
                if (d.m.stateSize(layer) > 0) d.putState(layer, slot, d.copyOf(slot, x.room, layer)) catch break;
            } else {
                stand.broken = false;
                return stand.at;
            }
        }
        // From the beginning: the pass that reads place 0 clears them.
        stand.* = .{};
        return 0;
    }
    /// The latest place of which there is a copy; 0: none.
    pub fn marked(d: *const Decoder, slot: usize) usize {
        return if (d.stands[slot].marks.last()) |x| x.place else 0;
    }
    /// The copy of one layer at that place.
    pub fn markedState(d: *const Decoder, slot: usize, layer: usize) []f32 {
        return d.copyOf(slot, d.stands[slot].marks.last().?.room, layer);
    }
    /// Room for a copy that comes from elsewhere, in the place of all others.
    /// Once `markedState` is filled for all layers, `goBack` goes there.
    /// `before`: the last two tokens before the place, the last first.
    pub fn markAt(d: *Decoder, slot: usize, place: usize, before: streams.Before) void {
        d.stands[slot] = .{ .broken = true };
        const room = d.stands[slot].marks.add(place);
        d.stands[slot].kept[room] = before;
    }
    /// Forgets all of a conversation's states.
    pub fn forget(d: *Decoder, slot: usize) void {
        d.stands[slot] = .{};
    }
    /// The states must stand where the rows go on; a run from place 0 begins
    /// with empty ones.
    fn beginStates(d: *Decoder, all: []const Row) card.Error!void {
        var seen: std.StaticBitSet(256) = .empty;
        var first: usize = 0;
        while (states.runAt(all, first)) |run| : (first += run.count) {
            if (run.slot >= 256 or seen.isSet(run.slot)) @panic("a conversation with states comes twice in one pass");
            seen.set(run.slot);
            const stand = &d.stands[run.slot];
            if (run.place == 0) {
                stand.* = .{ .broken = true, .before = d.m.grams.start() };
                for (0..d.own) |layer| if (d.m.stateSize(layer) > 0) @memset(d.stateOf(layer, run.slot), 0);
                if (d.card.m != null) try d.card.clearStates(run.slot);
            } else if (stand.broken or stand.at != run.place) @panic("a conversation goes on at a place where its states do not stand");
            stand.broken = true;
        }
    }
    fn endStates(d: *Decoder, all: []const Row, tokens: []const u32) void {
        var first: usize = 0;
        while (states.runAt(all, first)) |run| : (first += run.count) {
            const stand = &d.stands[run.slot];
            stand.at = run.place + run.count;
            stand.broken = false;
            for (tokens[run.first..][0..run.count]) |t| stand.before = streams.Grams.after(stand.before, t);
        }
    }
    /// What the tokens take out of the table of word pairs goes to `grams`.
    fn lookUp(d: *Decoder, ask: *const Ask) void {
        const g = &d.m.grams;
        const each = 2 * g.each;
        var first: usize = 0;
        while (states.runAt(ask.rows, first)) |run| : (first += run.count) {
            var before = d.stands[run.slot].before;
            for (run.first..run.first + run.count) |i| {
                g.rowsOf(ask.tokens[i], before, d.gram_rows[i * each ..][0..each]);
                before = streams.Grams.after(before, ask.tokens[i]);
            }
        }
        // The table may be larger than the memory: many wait for the disk
        // together.
        const Fetch = struct {
            d: *Decoder,
            pub fn run(j: *const @This(), i: usize) void {
                const table = &j.d.m.gram_table;
                exported.quantize.decodeRow(table.type, table.row(@intCast(j.d.gram_rows[i])), j.d.grams[i * table.in ..][0..table.in]) catch unreachable;
            }
        };
        const fetch: Fetch = .{ .d = d };
        d.engine.pool.each(ask.tokens.len * each, &fetch);
    }
    /// All streams begin with the same row: the words in `x` are laid out.
    fn repeat(d: *Decoder, n: usize) void {
        const width = d.m.width;
        const across = d.m.span();
        var i = n;
        while (i > 0) {
            i -= 1;
            for (@as(usize, @intFromBool(i == 0))..d.m.streams) |s| @memcpy(d.x[i * across + s * width ..][0..width], d.x[i * width ..][0..width]);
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
    }
    /// By which of the three a pair of a head turns: rows have pairs 1, 4, 7
    /// and so on, columns 2, 5, 8, as many as their sections say, and the
    /// time has the rest.
    pub fn axisOf(sections: [3]usize, pair: usize) usize {
        const axis = pair % 3;
        return if (axis > 0 and pair < 3 * sections[axis]) axis else 0;
    }
    /// `stop` is asked before each layer.
    pub fn read(d: *Decoder, asked: Ask, stop: anytype) (error{Cancelled} || card.Error)!void {
        const m = d.m;
        var ask = asked;
        const n = ask.tokens.len;
        const span = m.span();
        const half = m.turns[0].len;
        const line = @max(d.batch, linesOf(d.plan));
        std.debug.assert(n > 0 and n == ask.rows.len and n <= if (ask.prompt) d.batch else linesOf(d.plan));
        // Whole blocks: what they see is all there.
        std.debug.assert(n % d.plan.block == 0 and ask.rows[0].place % d.plan.block == 0);
        if (m.stateful()) try d.beginStates(ask.rows);
        // Such rows have no words that the table of word pairs knows.
        if (m.streams > 1 and (ask.heard != null or ask.spots != null)) @panic("a model of this family reads no pictures and no recordings here");
        if (ask.heard) |all| @memcpy(d.x[0 .. n * m.width], all) else d.words(ask.tokens, d.x);
        if (m.streams > 1) {
            d.repeat(n);
            d.lookUp(&ask);
            ask.grams = d.grams[0 .. n * m.grams.in()];
        }
        for (m.turns, 0..) |speeds, which| for (ask.rows, 0..) |row, i| for (d.turns[(which * line + i) * half ..][0..half], speeds, 0..) |*to, speed, pair| {
            const at: f64 = if (ask.spots) |all| @floatFromInt(all[i][axisOf(d.sections, pair)]) else @floatFromInt(row.place);
            const a = at * speed;
            to.* = .{ @floatCast(@cos(a) * m.turn_gain), @floatCast(@sin(a) * m.turn_gain) };
        };
        const scored = ask.to orelse d.logits;
        var from: usize = 0;
        while (from < n) : (from += batch) {
            const some: Some = .{ .d = d, .rows = ask.rows[from..@min(n, from + batch)], .turns = d.turns[from * half ..], .line = line * half, .x = d.x[from * span ..], .choices = ask.choices, .look = ask.look, .grams = if (m.streams > 1) ask.grams[from * m.grams.in() ..] else &.{} };
            for (m.layers[0..d.own], 0..) |*l, index| {
                if (stop.now()) return error.Cancelled;
                if (d.ahead) |h| if (h.taps.wants(index)) {
                    var taps = h.taps;
                    taps.out = taps.out[from * taps.from.len * m.width ..];
                    taps.keep(index, d.x[from * m.width ..][0 .. some.rows.len * m.width], m.width);
                };
                some.layer(l, index);
            }
            if (d.card.m != null or ask.scores == .none or (ask.scores == .last and from + batch < n)) continue;
            const first = if (ask.scores == .last) some.rows.len - 1 else 0;
            if (ask.look) |l| l.at(m.layers.len, .word);
            if (m.streams > 1) some.mix(m.norm, &m.end_down, &m.end_up) else some.normAll(m.norm);
            d.engine.product(&m.out, some.rows.len - first, d.normed[first * m.width ..], &.{}, scored[if (ask.scores == .last) 0 else from * m.vocabulary..]);
        }
        if (ask.look) |l| l.at(0, .away);
        if (d.card.m != null) try d.card.read(d.x[0 .. n * span], d.turns, line, ask, d.strengths, Host{ .d = d, .ask = ask }, if (d.ahead) |h| &h.taps else null, stop, scored);
        if (m.stateful()) d.endStates(ask.rows, ask.tokens);
        if (d.ahead) |h| h.saw(ask.rows);
        const lines: usize = switch (ask.scores) {
            .none => 0,
            .last => 1,
            .each => n,
        };
        if (m.out_gain != 1) for (scored[0 .. lines * m.vocabulary]) |*x| {
            x.* *= m.out_gain;
        };
        if (m.out_cap != 0) for (scored[0 .. lines * m.vocabulary]) |*x| {
            x.* = rows.capped(x.*, m.out_cap);
        };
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
        const size = d.shape.groupBytes();
        return .{ .shape = d.shape, .bytes = @alignCast(d.memory[((d.m.order[layer] * d.plan.slots + slot) * 2 * d.m.groups + group) * size ..][0..size]) };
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
            if (m.sharesOfAll()) for (row) |x| {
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
        /// What each of them takes out of the table of word pairs.
        grams: []const f32,

        fn layer(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            if (m.streams > 1) return s.streamedLayer(l, index);
            const n = s.rows.len;
            const normed = d.normed[0 .. n * m.width];
            if (s.look) |to| to.at(index, .look_back);
            s.normAll(l.attention_norm);
            if (d.measured) |to| to.add(index, .attention, 0, n, normed);
            if (m.carries(index)) s.state(l, index) else s.attention(l, index);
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
                // A layer with a state does not look back at places.
                if (m.carries(index)) return;
                const backs: Look.Backs = .{ .l = to, .d = d, .layer = index, .rows = s.rows };
                d.engine.pool.each(n, &backs);
                to.known[index].backs = true;
            }
        }
        /// The same for a family with several streams: see streams.sig.
        fn streamedLayer(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            if (s.look) |to| to.at(index, .look_back);
            if (index == m.grams.layer) s.fromTable(l, index);
            s.mix(l.look_norm, &l.look_down, &l.look_up);
            if (d.measured) |to| to.add(index, .attention, 0, n, d.normed[0 .. n * m.width]);
            if (m.carries(index)) s.state(l, index) else s.attention(l, index);
            s.spread();
            if (s.look) |to| to.at(index, .pick);
            s.mix(l.work_norm, &l.work_down, &l.work_up);
            d.toExperts(index, s.rows, s.choices, s.look);
            s.spread();
            if (s.look) |to| {
                to.at(index, .watching);
                // Which of all places a row saw is told only where it could
                // see all; and how strong streams are is not told.
                if (!to.whole or m.carries(index) or s.few()) return;
                const backs: Look.Backs = .{ .l = to, .d = d, .layer = index, .rows = s.rows };
                d.engine.pool.each(n, &backs);
                to.known[index].backs = true;
            }
        }
        /// Whether any row does not see all places before it.
        fn few(s: *const Some) bool {
            return for (s.rows) |row| {
                if (s.d.m.index.few(row.place)) break true;
            } else false;
        }
        /// The streams in `x` become one row each in `normed`.
        fn mix(s: *const Some, gain: []const f32, down: *const model.Matrix, up: *const model.Matrix) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const all = n * m.span();
            const norms: streams.Norms = .{ .streams = m.streams, .width = m.width, .x = s.x, .gain = gain, .eps = m.eps, .out = d.streamed };
            d.engine.pool.each(n, &norms);
            d.engine.product(down, n, d.streamed[0..all], &.{}, d.low);
            const narrow: streams.Narrow = .{ .streams = m.streams, .rank = m.rank, .line = down.out, .low = d.low, .out = d.narrow, .shares = d.spreads };
            d.engine.pool.each(n, &narrow);
            d.engine.product(up, n, d.narrow[0 .. n * m.rank], &.{}, d.opened);
            const blend: streams.Blend = .{ .streams = m.streams, .width = m.width, .x = d.streamed, .gate = d.opened, .out = d.normed };
            d.engine.pool.each(blend.parts(n), &blend);
        }
        /// What a part gave, in `normed`, goes to each stream.
        fn spread(s: *const Some) void {
            const d = s.d;
            const job: streams.Spread = .{ .streams = d.m.streams, .width = d.m.width, .x = s.x, .given = d.normed, .shares = d.spreads };
            d.engine.pool.each(s.rows.len, &job);
        }
        /// What the table of word pairs says goes to the streams.
        fn fromTable(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const span = m.span();
            const from = s.grams[0 .. n * m.grams.in()];
            d.engine.product(&l.gram_key, n, from, &.{}, d.opened);
            d.engine.product(&l.gram_value, n, from, &.{}, d.normed);
            const keys: streams.Norms = .{ .streams = m.streams, .width = m.width, .x = d.opened, .gain = l.gram_key_norm, .eps = m.eps, .out = d.opened };
            d.engine.pool.each(n, &keys);
            const asks: streams.Norms = .{ .streams = m.streams, .width = m.width, .x = s.x, .gain = l.gram_ask_norm, .eps = m.eps, .out = d.streamed };
            d.engine.pool.each(n, &asks);
            const weigh: streams.Weigh = .{ .streams = m.streams, .width = m.width, .keys = d.opened, .asks = d.streamed, .values = d.normed };
            d.engine.pool.each(n, &weigh);
            const lines: streams.Norms = .{ .streams = m.streams, .width = m.width, .x = d.opened, .gain = l.gram_row_norm, .eps = m.eps, .out = d.streamed };
            d.engine.pool.each(n, &lines);
            var first: usize = 0;
            while (states.runAt(s.rows, first)) |run| : (first += run.count) {
                const far: streams.Far = .{
                    .g = &m.grams,
                    .line = span,
                    .x = d.streamed[run.first * span ..],
                    .taken = d.opened[run.first * span ..],
                    .filter = l.gram_filter,
                    .held = d.stateOf(index, run.slot)[m.ownState(index)..],
                    .out = s.x[run.first * span ..],
                    .count = run.count,
                };
                d.engine.pool.each(far.parts(), &far);
            }
        }
        /// The index takes in the keys of the rows in `normed`, and says
        /// which pools those see that do not see all.
        fn find(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const normed = d.normed[0 .. n * m.width];
            const size = m.index.size;
            d.engine.product(&l.index_k, n, normed, &.{}, d.index_keys);
            var first: usize = 0;
            while (states.runAt(s.rows, first)) |run| : (first += run.count)
                streams.keepPools(m.index, d.index_keys[run.first * size ..][0 .. run.count * size], run.place, l.index_k_norm, m.eps, m.turns[0], d.stateOf(index, run.slot)[0..m.index.ring()], d.poolsOf(index, run.slot));
            if (!s.few()) return;
            d.engine.product(&l.index_q, n, normed, &.{}, d.index_asks);
            const pick: Pick = .{ .s = s, .l = l, .index = index };
            d.engine.pool.each(n, &pick);
        }
        /// What attention gives the rows in `normed`.
        fn attention(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const normed = d.normed[0 .. n * m.width];
            s.product(&l.q, normed, l.q_bias, if (m.family.stateful) d.fused else d.q);
            s.product(&l.k, normed, l.k_bias, d.k);
            s.product(&l.v, normed, l.v_bias, d.v);
            if (m.family.norms_after and l.q_norm.len > 0) for (0..n) |i| {
                const q = d.q[i * l.q_norm.len ..][0..l.q_norm.len];
                const k = d.k[i * l.k_norm.len ..][0..l.k_norm.len];
                matrix.norm(q, l.q_norm, m.eps, q);
                matrix.norm(k, l.k_norm, m.eps, k);
            };
            if (m.index.heads > 0) s.find(l, index);
            const keep: Keep = .{ .s = s, .l = l, .index = index };
            d.engine.pool.each(m.heads + m.groups, &keep);
            const attend: Attend = .{ .s = s, .index = index };
            d.engine.pool.each(m.heads * ((n + Attend.step - 1) / Attend.step), &attend);
            if (d.measured) |to| to.add(index, .heads, 0, n, d.mixed[0 .. n * l.o.in]);
            s.product(&l.o, d.mixed, l.o_bias, d.normed);
        }
        /// What a state gives the rows in `normed`, which it takes in.
        fn state(s: *const Some, l: *const model.Layer, index: usize) void {
            const d = s.d;
            const m = d.m;
            const n = s.rows.len;
            const shape = m.delta;
            const line = shape.mixed();
            const normed = d.normed[0 .. n * m.width];
            const alpha = d.steer[0 .. n * shape.values];
            const beta = d.steer[n * shape.values ..][0 .. n * shape.values];
            s.product(&l.mixed, normed, &.{}, d.fused);
            s.product(&l.zed, normed, &.{}, d.zed);
            s.product(&l.alpha, normed, &.{}, alpha);
            s.product(&l.beta, normed, &.{}, beta);
            var first: usize = 0;
            while (states.runAt(s.rows, first)) |run| : (first += run.count) {
                const all = d.stateOf(index, run.slot);
                const summed = d.summed_up[run.first * line ..][0 .. run.count * line];
                const short: states.Short = .{ .s = shape, .x = d.fused[run.first * line ..], .out = summed, .filter = l.filter, .held = all[0..shape.history()], .count = run.count };
                d.engine.pool.each(states.Short.parts(shape), &short);
                const rule: states.Rule = .{
                    .s = shape,
                    .mixed = summed,
                    .alpha = alpha[run.first * shape.values ..],
                    .beta = beta[run.first * shape.values ..],
                    .z = d.zed[run.first * shape.out() ..],
                    .rate = l.rate,
                    .step = l.step,
                    .gain = l.gain,
                    .eps = m.eps,
                    .sums = all[shape.history()..],
                    .out = d.mixed[run.first * shape.out() ..],
                    .count = run.count,
                    .plain = m.family.streamed,
                };
                d.engine.pool.each(shape.values, &rule);
            }
            if (d.measured) |to| to.add(index, .heads, 0, n, d.mixed[0 .. n * l.o.in]);
            s.product(&l.o, d.mixed, l.o_bias, d.normed);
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
                if (gain.len > 0) matrix.norm(row, gain, m.eps, row);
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
                    if (m.family.stateful) @memcpy(q, d.fused[(i * m.heads + part) * 2 * h ..][0..h]);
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
    /// The pools that a row sees, when it does not see all.
    const Pick = struct {
        s: *const Some,
        l: *const model.Layer,
        index: usize,
        pub fn run(j: *const Pick, i: usize) void {
            const s = j.s;
            const d = s.d;
            const x = d.m.index;
            const row = s.rows[i];
            if (!x.few(row.place)) return;
            const asks = d.index_asks[i * x.heads * x.size ..][0 .. x.heads * x.size];
            const half = d.m.turns[0].len;
            for (0..x.heads) |h| {
                const ask = asks[h * x.size ..][0..x.size];
                matrix.norm(ask, j.l.index_q_norm, d.m.eps, ask);
                streams.turn(ask, s.turns[i * half ..][0..half]);
            }
            const room = d.takeRoom();
            defer _ = d.taken.bitReset(room, .release);
            const scores = d.scores[room * scoreRoom(d.plan.context) ..][0..x.poolsOf(row.place + 1)];
            streams.choose(x, asks, d.poolsOf(j.index, row.slot), scores, d.picks[i * x.top ..][0..x.top]);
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
                const out = d.mixed[(i * m.heads + head) * h ..][0..h];
                @memset(out, 0);
                if (m.index.few(s.rows[i].place)) {
                    // The pools that the index chose, and behind the last
                    // pool all places.
                    const x = m.index;
                    const list = d.picks[i * x.top ..][0..x.top];
                    const ends = x.poolsOf(own) * x.pool;
                    const count = x.top * x.pool + own - ends;
                    for (scores[0..count], 0..) |*to, k| to.* = rows.capped(keys.dot(placeIn(x, list, ends, k), q) * m.score_scale, m.attention_cap);
                    _ = matrix.softmax(scores[0..count]);
                    for (scores[0..count], 0..) |w, k| values.add(placeIn(x, list, ends, k), out, w);
                } else {
                    for (scores[lost..seen], lost..) |*to, p| to.* = rows.capped(keys.dot(p, q) * m.score_scale, m.attention_cap);
                    _ = matrix.softmax(scores[lost..seen]);
                    for (scores[lost..seen], lost..) |w, p| values.add(p, out, w);
                }
                if (m.family.stateful) for (out, d.fused[((i * m.heads + head) * 2 + 1) * h ..][0..h]) |*x, much| {
                    x.* *= states.sigmoid(much);
                };
            }
        }
    };
    /// The `k`-th place that a row sees: of the chosen pools, then from
    /// `ends` on.
    fn placeIn(x: streams.Index, list: []const u32, ends: usize, k: usize) usize {
        const pool = k / x.pool;
        return if (pool < list.len) list[pool] * x.pool + k % x.pool else ends + k - list.len * x.pool;
    }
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
