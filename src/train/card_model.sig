//! model.sig's Model on the card: the same passes over the same weights, and
//! the optimizer. What the products read is 16 bit (bf16), what is added up
//! 32 bit. Frozen weights are bf16 or 4 or 8 bits, widened when their turn comes.
//! Everything lies in one block of the card's memory, whose size is known
//! before a weight is read.
//!
//! The host's Model stays the description; its adapters and states are
//! brought up to date by `pull`.
const std = @import("std");
const card = @import("card.sig");
const card_parts = @import("card_parts.sig");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const load = @import("load.sig");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const experts = @import("experts.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;
const quantize = @import("model_export").quantize;
const Format = @import("practise.sig").Format;

const Device = card.Device;
const Host = model.Model(f32);
const lineOf = kernels.lineOf;
const args = kernels.args;
const lower = kernels.lower;
const upper = kernels.upper;
const model_side = @import("delta.sig").most_side;
pub const Error = card.Error || error{ Stopped, NotEnoughMemory, NotANumber };

/// Why the card cannot take this shape, or null. `most`: the longest line;
/// `writes`: it is also to write answers.
pub fn refusal(s: *const model.Shape, most: usize, writes: bool) ?[]const u8 {
    const state = &s.delta;
    if (state.key > teams.still_keys or state.key % 4 != 0 or state.value > model_side or state.value % 16 != 0) return "its layers with a state have a size that the card's kernels do not take";
    if (s.head > 256 or s.head % 4 != 0 or (s.gated and s.head % 16 != 0)) return "its heads have a size that the card's kernels do not take";
    if (s.width % 8 != 0 or s.inner % 8 != 0) return "its layers have a size that the card's kernels do not take";
    if (writes and (s.look_cap > 0 or (s.window > 0 and most > s.window))) return "its layers are of a form that is not known here";
    return null;
}

pub const Plan = struct {
    /// Longest line in tokens.
    most: usize,
    /// Layers whose work stays on the card until their way back; that of the
    /// others is done again. From 1, the last layer, to all.
    kept: usize = 1,
    /// Layers, from the first, whose frozen matrices wait in RAM and come to
    /// the card when it is their turn.
    away: usize = 0,
    /// Most of them that are fetched before their turn.
    ahead: usize = 2,
    /// The inputs of the layers wait in RAM for the way back.
    inputs_away: bool = false,
    /// The adapter as it began is kept beside the one that learns.
    keep_start: bool = false,
    dropout: bool,
    /// It gives vectors and no words: the last matrix is not there.
    vectors: bool = false,
    /// As in model.sig.
    practise: ?Format = null,
    follows: bool = false,
    states: optimizer.Kind,
    /// The optimizer's memories wait in RAM; each comes for its step.
    states_away: bool = false,
    /// Of a model whose layers are shared out: how many come before those of
    /// this card, whether the words enter here, and whether the scores and the
    /// losses are made here.
    before: usize = 0,
    starts: bool = true,
    ends: bool = true,
    /// By parameter: its optimizer's memories are on another card. Empty: none.
    guests: []const bool = &.{},
    /// Only these rows of a word table that learns, the first and how many,
    /// lie here with their memories. `Model.params` then has all as they are
    /// now, for the words of a line.
    table_rows: ?[2]usize = null,
    /// Not 0: it also writes answers, so many at once, of so many tokens with
    /// their prompt, and remembers from `least` to `most` tokens in all.
    answers: struct { rows: usize = 0, longest: usize = 0, least: usize = 0, most: usize = 0 } = .{},
};

const State = card_parts.State;
const Work = struct {
    h: u64 = 0,
    q0: u64 = 0,
    k0: u64 = 0,
    q: u64 = 0,
    k: u64 = 0,
    v: u64 = 0,
    log: u64 = 0,
    seen: u64 = 0,
    mid: u64 = 0,
    h2: u64 = 0,
    g: u64 = 0,
    u: u64 = 0,
    // Gated attention: the gates, and what was seen before them.
    gates: u64 = 0,
    core: u64 = 0,
    // A layer with a state.
    mixed: u64 = 0,
    zed: u64 = 0,
    small: [2]u64 = @splat(0),
    ranks: [model.module_count]u64 = @splat(0),
    /// What each half made, before the norm behind it.
    made: [2]u64 = @splat(0),
    // Of experts: `g` and `u` have a row for each answer, and so have these.
    shares: u64 = 0,
    expert_ranks: [3]u64 = @splat(0),
    side: ?*Side = null,
};
/// What the host knows of a layer made of experts: who answers which tokens.
const Side = struct { choice: experts.Choice = .{}, shares: []f32 = &.{} };

pub const Engine = struct {
    d: Device,
    m: *Host,
    plan: Plan,
    lanes: usize = 0,
    /// Rows of scores at a time.
    logit_rows: usize = 0,

    // Places on the card. Of the frozen weights and vectors:
    table: u64 = 0,
    out: u64 = 0,
    last: u64 = 0,
    layers: []Layer = &.{},
    params: []State = &.{},
    /// For all layers, and for those that are near.
    turns: [2]u64 = @splat(0),
    between: []u64 = &.{},
    /// Where a matrix of a layer lies in its slot, and the size of a slot.
    /// Without a state, and with one.
    offsets: [2][model.module_count]usize = @splat(@splat(0)),
    /// The same of the router and then of every matrix of an expert.
    more_offsets: []usize = &.{},
    layer_bytes: usize = 0,
    slots: [card.most_slots]u64 = undefined,
    slot_count: usize = 0,
    /// The layer in each slot.
    holds: [card.most_slots]usize = @splat(nobody),
    ahead: usize = 0,
    ram: []u8 = &.{},
    // The same for the optimizer's memories: the parameter in each slot, and
    // the bytes of all in RAM.
    state_slots: [card.state_slots]u64 = @splat(0),
    state_holds: [card.state_slots]usize = @splat(nobody),
    state_bytes: usize = 0,
    // Muon: a matrix before and after a turn; its square, the square of that,
    // both together; the length of a gradient.
    turning: [2]u64 = @splat(0),
    small: [3]u64 = @splat(0),
    length_at: u64 = 0,
    /// Not 0: so many places for the inputs of the layers, in turn.
    ring: usize = 0,
    /// Whose input is in each.
    inputs: [card.input_slots]usize = @splat(0),
    /// The adapter that passes see: what learns, none, or what it began as.
    with: model.With = .own,
    /// A pass without the rounding of `Plan.practise`.
    plainly: bool = false,
    rooms: []Work = &.{},
    work: []Work = &.{},
    // Rooms that every layer uses.
    segments: u64 = 0,
    wide: u64 = 0,
    /// What an adapter adds to its matrix.
    added: u64 = 0,
    /// For formats of `practise` whose scales do not lie in blocks of 32: the
    /// largest number of every 16, the scales, and for each layer the largest
    /// of q, k and v, of gate and up, of o and of down, with whether that is known.
    peaks: u64 = 0,
    spans: u64 = 0,
    tops: u64 = 0,
    top_known: []bool = &.{},
    seen32: u64 = 0,
    z: u64 = 0,
    y: [2]u64 = @splat(0),
    dx: u64 = 0,
    dh: u64 = 0,
    d16: [2]u64 = @splat(0),
    dz: u64 = 0,
    dseen: u64 = 0,
    dq: u64 = 0,
    dk: u64 = 0,
    dv: u64 = 0,
    d_heads: u64 = 0,
    about: u64 = 0,
    rms: u64 = 0,
    along: u64 = 0,
    ranks16: u64 = 0,
    /// DoRA: what a layer gave, and the pull on it.
    sized: [2]u64 = @splat(0),
    /// Turns of the tokens of a line that has places on three axes.
    own_turns: u64 = 0,
    by_token: bool = false,
    /// `Line.beside` of the line that is worked on.
    beside: usize = 0,
    /// The pull on the gates of attention.
    d_gates: u64 = 0,
    // Of a head wider than 128: scores and pulls [token][token], and both as
    // 16 bits.
    tables: [2]u64 = @splat(0),
    thin: [2]u64 = @splat(0),
    /// All heads go that way: also those that see a window, or whose scores
    /// have bounds.
    whole: bool = false,
    /// {first, end} of what a token sees through a window; 0: no windows.
    near_segments: u64 = 0,
    /// The pull on what a half of a layer made, before its norm and behind.
    d_half: [2]u64 = @splat(0),
    // Experts. A row for each answer: what they read, and what they give or
    // the pull on that; the pulls between.
    asked_x: u64 = 0,
    given: u64 = 0,
    given16: u64 = 0,
    d_answers: u64 = 0,
    /// The router's scores, or the pulls on them.
    routes: u64 = 0,
    /// Of every answer: how much its share is worth.
    worths: u64 = 0,
    /// Where rows come from or go to.
    lists_at: u64 = 0,
    /// Each token's answers as a group for `give`; and ones.
    own_answers: u64 = 0,
    ones: u64 = 0,
    // Layers with a state, see `forwardDelta`.
    summed: u64 = 0,
    d_summed: u64 = 0,
    unit_by: u64 = 0,
    units: u64 = 0,
    d_units: u64 = 0,
    unit_along: u64 = 0,
    rates: u64 = 0,
    /// The numbers from 0 on, for `join`.
    places_from: u64 = 0,
    state: u64 = 0,
    d_state: u64 = 0,
    dropped: u64 = 0,
    dropped_back: u64 = 0,
    // Answers that are written.
    places: usize = 0,
    keys: u64 = 0,
    known: u64 = 0,
    runs: u64 = 0,
    places_at: u64 = 0,
    draw_keys: u64 = 0,
    drawn: u64 = 0,
    recall_room: u64 = 0,
    recall: ?*const model.Recall = null,
    // The words that count.
    index: u64 = 0,
    picked: u64 = 0,
    picked16: u64 = 0,
    normed: u64 = 0,
    d_picked: u64 = 0,
    logits: u64 = 0,
    /// Of the model that is followed, and its vectors.
    asked: u64 = 0,
    asked16: u64 = 0,
    pull16: u64 = 0,
    losses: u64 = 0,
    right: u64 = 0,
    pulls: u64 = 0,
    groups: u64 = 0,
    sums: u64 = 0,
    /// All gradients, one after the other.
    gradients: u64 = 0,
    gradient_bytes: usize = 0,
    /// Of these, from the first: those that all copies of the model have.
    alike_bytes: u64 = 0,
    /// The whole word table as the products read it, when only some of its
    /// rows are here as they learn.
    table16: u64 = 0,
    /// What the card before gave, for the first of these layers.
    given_rows: []const f32 = &.{},

    /// The matrices that do not learn come first, so their places hang on
    /// nothing that a run can choose but the model and its bits.
    still_bytes: u64 = 0,
    /// Set before `fill`: they are there already, from the run before.
    still_there: bool = false,

    // On the host.
    /// Gradients of the eyes that the card does not have yet.
    eyes_wait: bool = false,
    stage: []u8 = &.{},
    words: []f32 = &.{},
    numbers: []u32 = &.{},
    lists: []u32 = &.{},
    sides: []Side = &.{},

    // What it shares with the picture model's engine.
    const Common = card_parts.Parts(Engine);
    const nobody = card_parts.nobody;
    pub const stateRoom = Common.stateRoom;
    pub const push = Common.push;
    pub const pushWeight = Common.pushWeight;
    pub const pullWeight = Common.pullWeight;
    pub const pullState = Common.pullState;
    pub const pullWeights = Common.pullWeights;
    pub const pull = Common.pull;
    const matrixBytes = Common.matrixBytes;
    const To = Common.To;
    const store = Common.store;
    const slotOf = Common.slotOf;
    const begin = Common.begin;
    const end = Common.end;
    const multiply = Common.multiply;
    const convert = Common.convert;
    const limitOf = Common.limitOf;
    const forwardNorm = Common.forwardNorm;
    const plus = Common.plus;
    const normBack = Common.normBack;

    /// `now`: how long DoRA's rows are, `now_start`: were at the start.
    /// `all_a`, `all_b`: the halves of a crew's adapters, below and beside
    /// each other.
    const Linear = struct { weight: u64 = 0, bias: u64 = 0, now: u64 = 0, now_start: u64 = 0, all_a: u64 = 0, all_b: u64 = 0 };
    const Layer = struct {
        linear: [model.module_count]Linear = @splat(.{}),
        /// The router, and the three matrices of each expert.
        more: []Linear = &.{},
        after: [2]u64 = @splat(0),
        first: u64 = 0,
        second: u64 = 0,
        q: u64 = 0,
        k: u64 = 0,
        /// What does not learn of a layer with a state.
        still: ?struct { sums: u64, rate: u64, step: u64, gain: u64 } = null,
    };

    /// Finds a place for everything on a device that only counts, so that
    /// the size is known: `e.d.used` afterwards.
    pub fn init(e: *Engine, memory: *Memory, m: *Host, plan: Plan) Error!void {
        e.* = .{ .d = .{ .kind = .counted, .size = std.math.maxInt(u64) }, .m = m, .plan = plan };
        const s = &m.shape;
        if (!plan.starts or !plan.ends or plan.guests.len > 0 or plan.table_rows != null) {
            e.params = try memory.take(State, m.params.len);
            e.mark();
        }
        e.layers = try memory.take(Layer, s.layers);
        e.between = try memory.take(u64, s.layers + 1);
        e.rooms = try memory.take(Work, s.layers);
        if (plan.practise) |f| if (f.needsWhole()) {
            e.top_known = try memory.take(bool, s.layers * (4 + 2 * @as(usize, s.experts)));
        };
        e.work = e.rooms[0..plan.kept];
        e.words = try memory.take(f32, plan.most * @max(s.width, s.head, s.experts + 2 * s.used));
        if (s.experts > 0) {
            const count = 1 + 3 * s.experts;
            const all = try memory.take(Linear, s.layers * count);
            for (e.layers, 0..) |*o, i| o.* = .{ .more = all[i * count ..][0..count] };
            e.more_offsets = try memory.take(usize, count);
            e.lists = try memory.take(u32, plan.most * s.used);
            e.sides = try memory.take(Side, s.layers);
            for (e.sides) |*x| {
                try x.choice.prepare(memory, s, plan.most);
                x.shares = try memory.take(f32, plan.most * s.used);
            }
        } else for (e.layers) |*o| o.* = .{};
        try Common.initLearning(e, memory, plan.most * 3);
        e.ahead = @min(plan.ahead, card.most_slots - 1);
        try e.placeAll();
    }
    /// Which parameters are on this card, and what of them.
    fn mark(e: *Engine) void {
        const m = e.m;
        const plan = &e.plan;
        const last: *const model.Weight(f32) = if (m.shape.tied) &m.table else &m.out;
        for (e.params) |*o| o.elsewhere = true;
        if (plan.starts) e.markWeight(&m.table);
        if (plan.ends) {
            e.markOne(m.last.param);
            e.markWeight(last);
        }
        for (m.layers) |*l| {
            for (&l.linear) |*x| e.markLinear(x);
            if (m.shape.experts > 0) {
                e.markLinear(&l.router);
                for (l.experts) |*one| for (&one.linear) |*x| e.markLinear(x);
            }
            for ([_]u32{ l.first.param, l.second.param, l.q.param, l.k.param }) |i| e.markOne(i);
        }
        if (plan.starts) if (m.eyes) |own| for (own.blocks) |*b| for (&b.linear) |*x| for ([_]u32{ x.a, x.b, x.length }) |i| e.markOne(i);
        for (plan.guests, 0..) |yes, i| e.params[i].guest = yes;
        if (plan.table_rows) |rows| {
            const o = &e.params[m.table.param];
            o.from = rows[0] * m.shape.width;
            o.count = rows[1] * m.shape.width;
            o.guest = false;
            o.whole_pull = m.shape.tied and plan.ends and !plan.vectors;
        }
    }
    fn markLinear(e: *Engine, x: *const model.Linear(f32)) void {
        if (x.out == 0) return;
        e.markWeight(&x.weight);
        for ([_]u32{ x.a, x.b, x.length, x.bias_param }) |i| e.markOne(i);
    }
    /// After `init` with all layers in `all`, on a model of its own: only those
    /// from `from` up to `to` are for this card.
    pub fn takeLayers(e: *Engine, all: @FieldType(Host, "layers"), from: usize, to: usize) Error!void {
        const m = e.m;
        const n = to - from;
        m.layers = all[from..to];
        m.shape.layers = n;
        e.plan.before = from;
        e.layers = e.layers.ptr[0..n];
        e.between = e.between.ptr[0 .. n + 1];
        e.rooms = e.rooms.ptr[0..n];
        e.mark();
        Common.countPulls(e);
        try e.placed(@min(e.work.len, n));
    }
    fn markOne(e: *Engine, param: u32) void {
        if (param != model.no_param) e.params[param].elsewhere = false;
    }
    fn markWeight(e: *Engine, w: *const model.Weight(f32)) void {
        if (w.* == .param) e.markOne(w.param);
    }
    /// After `init`: lets so many layers wait in RAM.
    pub fn putAway(e: *Engine, layers: usize) Error!void {
        e.plan.away = if (e.layer_bytes == 0) 0 else @min(layers, e.m.shape.layers);
        try e.placed(e.work.len);
    }
    /// After `init`: as few layers as must be wait in RAM. False when it is
    /// too much for the card even so.
    pub fn fit(e: *Engine, room: u64) Error!bool {
        while (e.d.used > room) {
            if (e.layer_bytes == 0 or e.plan.away == e.m.shape.layers) return false;
            try e.putAway(e.plan.away + 1);
        }
        return true;
    }
    pub fn ramBytes(e: *const Engine) usize {
        return e.statesAt() + e.state_bytes;
    }
    /// They come behind the layers and their inputs.
    pub fn statesAt(e: *const Engine) usize {
        return e.plan.away * e.layer_bytes + if (e.ring > 0) std.mem.alignForward(usize, e.m.shape.layers * e.inputBytes(), 256) else 0;
    }
    /// After `init`: the optimizer's memories wait in RAM.
    pub fn putStatesAway(e: *Engine) Error!void {
        e.plan.states_away = true;
        try e.placed(e.work.len);
    }
    /// After `init`: only the inputs of a few layers are on the card.
    pub fn putInputsAway(e: *Engine) Error!void {
        e.plan.inputs_away = e.m.shape.layers >= card.input_slots;
        try e.placed(e.work.len);
    }
    fn inputBytes(e: *const Engine) usize {
        return e.plan.most * e.m.shape.width * 4;
    }
    /// After `init`: keeps the work of as many layers as `room` bytes hold.
    pub fn keepMore(e: *Engine, room: u64) Error!void {
        const least = e.work.len;
        if (e.d.used >= room) return;
        var n = e.m.shape.layers;
        while (n > least) : (n -= 1) {
            try e.placed(n);
            if (e.d.used <= room) return;
        }
        try e.placed(least);
    }
    fn placed(e: *Engine, kept: usize) Error!void {
        e.work = e.rooms[0..kept];
        e.d.used = 0;
        try e.placeAll();
    }
    fn frozenBytes(w: *const model.Weight(f32), rows: usize, cols: usize) usize {
        return switch (w.*) {
            .plain => matrixBytes(rows, cols),
            .packed_rows => |p| rows * (cols / 32 * p.type.blockBytes()),
            .param => 0,
        };
    }
    fn frozen(e: *Engine, w: *const model.Weight(f32), rows: usize, cols: usize) Error!u64 {
        const bytes = frozenBytes(w, rows, cols);
        return if (bytes == 0) 0 else e.d.take(bytes);
    }
    fn vector(e: *Engine, x: []const f32) Error!u64 {
        return if (x.len == 0) 0 else e.d.take(x.len * 4);
    }
    fn placeAll(e: *Engine) Error!void {
        const d = &e.d;
        const m = e.m;
        const s = &m.shape;
        const n = e.plan.most;
        const size = s.heads * s.head;
        const narrow = s.groups * s.head;
        e.lanes = if (s.head <= 64) 64 else if (s.head <= 128) 128 else 256;
        const state = &s.delta;
        const queries = s.heads * s.query();
        const seen = @max(size, state.out());
        const fused = @max(queries, seen);
        // The table alone is read on the host when another matrix is last.
        if (s.tied and !e.plan.vectors and e.plan.ends) e.table = try e.frozen(&m.table, s.vocab, s.width);
        if (!s.tied and !e.plan.vectors and e.plan.ends) e.out = try e.frozen(&m.out, s.vocab, s.width);
        for (0..m.layers.len) |l| {
            var all = e.matrices(l);
            while (all.next()) |x| x.own.weight = if (l < e.plan.away) 0 else try e.frozen(&x.at.weight, x.at.out, x.at.in);
        }
        e.still_bytes = d.used;
        if (e.plan.ends) e.last = try e.vector(m.last.gain);
        // Any layer fits in the place of another.
        e.layer_bytes = 0;
        for (m.layers) |*l| {
            var all: usize = 0;
            for (&l.linear, &e.offsets[@intFromBool(l.still != null)]) |*x, *o| {
                o.* = all;
                all += std.mem.alignForward(usize, frozenBytes(&x.weight, x.out, x.in), 256);
            }
            for (e.more_offsets, 0..) |*o, i| {
                const x = if (i == 0) &l.router else &l.experts[(i - 1) / 3].linear[(i - 1) % 3];
                o.* = all;
                all += std.mem.alignForward(usize, frozenBytes(&x.weight, x.out, x.in), 256);
            }
            e.layer_bytes = @max(e.layer_bytes, all);
        }
        e.slot_count = @min(e.plan.away, @min(e.plan.ahead + 1, card.most_slots));
        for (e.slots[0..e.slot_count]) |*x| x.* = try d.take(e.layer_bytes);
        var widest: usize = 0;
        var longest: usize = 0;
        var sized: usize = 0;
        var added: usize = 0;
        var tallest: usize = 0;
        // Of the layers without a state, and of those with one.
        var ranks: [2][model.module_count]bool = @splat(@splat(false));
        var asked = false;
        for (m.layers, e.layers, 0..) |*from, *to, l| {
            var all = e.matrices(l);
            while (all.next()) |one_of| {
                const x = one_of.at;
                const o = one_of.own;
                // Matrices that were one share what learns.
                const again = x.like != null and x.first > 0;
                if (x.a != model.no_param) if (m.crew) |c| {
                    const row = matrixBytes(1, x.in);
                    o.all_a = try d.take(m.rank * row);
                    o.all_b = try d.take(matrixBytes(x.out, m.rank));
                    for (c.ones, 0..) |*one, k| {
                        e.params[x.a + k * c.each].w16 = o.all_a + one.at * row;
                        e.params[x.b + k * c.each].w16 = try d.take(matrixBytes(x.out, one.rank));
                    }
                } else if (!again) for ([_]u32{ x.a, x.b }) |i| {
                    const bytes = matrixBytes(m.params[i].rows, m.params[i].cols);
                    e.params[i].w16 = try d.take(bytes);
                    if (e.plan.keep_start) e.params[i].start = try d.take(bytes);
                };
                if (x.length != model.no_param) {
                    o.now = try d.take(x.out * 4);
                    if (e.plan.keep_start) {
                        if (!again) e.params[x.length].start = try d.take(m.params[x.length].w.len * 4);
                        o.now_start = try d.take(x.out * 4);
                    }
                    sized = @max(sized, x.out);
                }
                o.bias = try e.vector(x.bias);
                if (e.plan.practise != null and x.a != model.no_param) added = @max(added, x.out * x.in * 4);
                if (x.weight != .plain or (e.plan.practise != null and !x.exact)) widest = @max(widest, matrixBytes(x.out, x.in));
                longest = @max(longest, x.in);
                tallest = @max(tallest, x.out);
                if (x.a == model.no_param) continue;
                if (one_of.i < model.module_count) ranks[@intFromBool(from.still != null)][one_of.i] = true else asked = true;
            }
            for (&to.after, &from.after) |*o, *x| o.* = try e.vector(x.gain);
            inline for (.{ "first", "second", "q", "k" }) |name| @field(to, name) = try e.vector(@field(from, name).gain);
            if (from.still) |*x| to.still = .{ .sums = try e.vector(x.sums), .rate = try e.vector(x.rate), .step = try e.vector(x.step), .gain = try e.vector(x.gain) };
        }
        const cut_table = s.tied and e.plan.table_rows != null;
        if (!e.plan.vectors and e.plan.ends) {
            if ((m.table == .param and !cut_table) or (!s.tied and m.out == .param)) widest = @max(widest, matrixBytes(s.vocab, s.width));
            if (cut_table) e.table16 = try d.take(matrixBytes(s.vocab, s.width));
        }
        try Common.placeLearning(e);
        // Lines of ranks that begin at another place reach past the last row.
        const rank_rows = n + @intFromBool(m.crew != null);
        if (m.crew != null) e.places_from = try d.take(m.rank / 16 * 4);
        for (&e.turns, [_]usize{ m.turns.len, m.near_turns.len }) |*x, half| x.* = try d.take(n * half * 8);
        if (m.eyes != null) e.own_turns = try d.take(n * m.turns.len * 8);
        e.segments = try d.take(n * 8);
        const windows = s.window > 0 and n > s.window;
        e.near_segments = if (windows) try d.take(n * 8) else 0;
        e.whole = e.lanes > 128 or s.look_cap > 0 or windows;
        const after = m.layers.len > 0 and m.layers[0].after[0].there();
        // Rows of what lies between the halves of the second half.
        const answers = if (s.experts > 0) n * s.used else n;
        e.ring = if (e.plan.inputs_away) card.input_slots else 0;
        for (e.between, 0..) |*b, i| b.* = if (e.ring > 0 and i >= e.ring) e.between[i - e.ring] else try d.take(e.inputBytes());
        var spare: u64 = 0;
        for (e.work, 0..) |*w, i| {
            if (i == 1) spare = d.base + d.used;
            w.* = .{
                .h = try d.take(matrixBytes(n, s.width)),
                .seen = try d.take(matrixBytes(n, seen)),
                .mid = try d.take(n * s.width * 4),
                .h2 = try d.take(matrixBytes(n, s.width)),
                .g = try d.take(matrixBytes(answers, s.inner)),
                .u = try d.take(matrixBytes(answers, s.inner)),
            };
            if (after) for (&w.made) |*x| {
                x.* = try d.take(n * s.width * 4);
            };
            if (s.experts > 0) {
                w.side = &e.sides[i];
                w.shares = try d.take(answers * 4);
                if (asked) for (&w.expert_ranks) |*x| {
                    x.* = try d.take(matrixBytes(answers, m.expert_rank));
                };
            }
            // The first is for all layers, the others have one each.
            const own = if (i == 0) null else m.layers[s.layers - e.work.len + i].still;
            const attends = i == 0 or own == null;
            const keeps = state.keys > 0 and (i == 0 or own != null);
            if (attends) {
                w.q = try d.take(s.heads * n * e.lanes * 2);
                w.k = try d.take(s.groups * n * e.lanes * 2);
                w.v = try d.take(s.groups * n * e.lanes * 2);
                w.log = try d.take(s.heads * n * 4);
                if (s.qk_norm) {
                    w.q0 = try d.take(n * size * 4);
                    w.k0 = try d.take(n * narrow * 4);
                }
                if (s.gated) for ([_]*u64{ &w.gates, &w.core }) |x| {
                    x.* = try d.take(matrixBytes(n, size));
                };
            }
            if (keeps) {
                w.mixed = try d.take(matrixBytes(n, state.mixed()));
                w.zed = try d.take(matrixBytes(n, state.out()));
                for (&w.small) |*x| x.* = try d.take(n * state.values * 4);
            }
            for (&w.ranks, ranks[0], ranks[1]) |*r, one, other| if ((one and attends) or (other and keeps)) {
                r.* = try d.take(matrixBytes(rank_rows, m.rank));
            };
        }
        if (e.work.len == 1) spare = d.base + d.used;
        try e.placeAnswers(spare);
        e.wide = try d.take(widest);
        if (added > 0) e.added = try d.take(added);
        if (e.plan.practise) |f| if (f.block() == null) {
            e.peaks = try d.take(widest / 8 + 16);
            // (while the largest is looked for: a number for each row)
            e.spans = try d.take(widest / 8 + 16 + 12 * tallest);
            if (f.needsWhole()) {
                e.tops = try d.take(4 * e.top_known.len);
                @memset(e.top_known, false);
            }
        };
        e.seen32 = try d.take(n * seen * 4);
        e.z = try d.take(matrixBytes(answers, s.inner));
        if (after or s.half_gain != 1) for (&e.d_half) |*x| {
            x.* = try d.take(n * s.width * 4);
        };
        if (s.experts > 0) {
            e.asked_x = try d.take(matrixBytes(answers, s.width));
            e.given = try d.take(answers * s.width * 4);
            e.given16 = try d.take(matrixBytes(answers, s.width));
            e.routes = try d.take(n * s.experts * 4);
            e.worths = try d.take(answers * 8);
            e.lists_at = try d.take(answers * 4);
            e.own_answers = try d.take(n * 12);
            e.ones = try d.take(s.width * 4);
        }
        for (&e.y) |*y| y.* = try d.take(n * fused * 4);
        e.dx = try d.take(n * s.width * 4);
        e.dh = try d.take(n * s.width * 4);
        for (&e.d16) |*x| x.* = try d.take(@max(matrixBytes(n, @max(fused, s.width, state.mixed(), s.experts)), matrixBytes(answers, s.inner)));
        e.dz = try d.take(answers * s.inner * 4);
        e.dseen = try d.take(n * seen * 4);
        e.dq = try d.take(n * size * 4);
        e.dk = try d.take(n * narrow * 4);
        e.dv = try d.take(n * narrow * 4);
        e.d_heads = try d.take(s.heads * n * e.lanes * 2);
        e.about = try d.take(s.heads * n * 8);
        for ([_]*u64{ &e.rms, &e.along }) |x| x.* = try d.take(n * @max(s.heads, state.values) * 4);
        if (s.gated) e.d_gates = try d.take(n * size * 4);
        if (e.whole) {
            for (&e.tables) |*x| x.* = try d.take(n * n * 4);
            for (&e.thin) |*x| x.* = try d.take(matrixBytes(n, n));
        }
        if (state.keys > 0) {
            const blocks = teams.stillBlocks(state.values, state.value);
            const rows = 2 * state.keys;
            for ([_]*u64{ &e.summed, &e.d_summed }) |x| x.* = try d.take(n * state.mixed() * 4);
            for ([_]*u64{ &e.unit_by, &e.unit_along }) |x| x.* = try d.take(n * rows * 4);
            for ([_]*u64{ &e.units, &e.d_units }) |x| x.* = try d.take(n * rows * teams.still_keys * 4);
            e.rates = try d.take(n * state.values * 8);
            e.state = try d.take(teams.stillBytes(blocks, n));
            e.d_state = try d.take(teams.stillPulls(blocks, n));
        }
        e.ranks16 = try d.take(matrixBytes(rank_rows, m.rank));
        if (sized > 0) for (&e.sized) |*x| {
            x.* = try d.take(matrixBytes(n, sized));
        };
        if (e.plan.dropout) {
            e.dropped = try d.take(matrixBytes(n, longest));
            e.dropped_back = try d.take(n * longest * 4);
        }
        e.logit_rows = @min(std.mem.alignForward(usize, n, 128), std.math.clamp((192 << 20) / (s.vocab * 6) / 128, 1, 16) * 128);
        e.index = try d.take(n * 4);
        e.picked = try d.take(n * s.width * 4);
        e.picked16 = try d.take(matrixBytes(n, s.width));
        e.d_picked = try d.take(n * s.width * 4);
        e.normed = try d.take(n * s.width * 4);
        if (!e.plan.vectors and e.plan.ends) {
            e.logits = try d.take(e.logit_rows * lineOf(s.vocab) * 4);
            e.pull16 = try d.take(matrixBytes(e.logit_rows, s.vocab));
            if (e.plan.follows) {
                e.asked = try d.take(e.logit_rows * lineOf(s.vocab) * 4);
                e.asked16 = try d.take(matrixBytes(n, s.width));
            }
        }
        e.losses = try d.take(n * 4);
        e.right = try d.take(n * 4);
        e.pulls = try d.take(n * 4);
        e.groups = try d.take(n * 12);
    }

    /// While answers are written nothing is learned: what they need lies over
    /// the work of all layers but the first, and goes past it when it must.
    fn placeAnswers(e: *Engine, from: u64) Error!void {
        const a = &e.plan.answers;
        if (a.rows == 0) return;
        const d = &e.d;
        const s = &e.m.shape;
        const each = s.layers * s.groups * e.lanes * 2;
        var at = from;
        for ([_]*u64{ &e.runs, &e.places_at, &e.draw_keys, &e.drawn, &e.recall_room }, [_]usize{ a.rows * 16, e.plan.most * 4, a.rows * 8, a.rows * 4, a.rows * s.heads * a.longest * 4 }) |x, bytes| {
            x.* = at;
            at += std.mem.alignForward(u64, bytes, 256);
        }
        const taken = d.base + d.used;
        e.places = @max(a.least, @min(a.most, (taken -| at) / (2 * each)));
        e.keys = at;
        e.known = at + e.places * each;
        at += e.places * each * 2;
        if (at > taken) _ = try d.take(at - taken);
    }

    // ── To the card and back ────────────────────────────────────────────

    /// Takes the real device and sends the weights there. The device has the
    /// bytes that `init` counted; `ram` has `ramBytes`.
    pub fn fill(e: *Engine, d: Device, ram: []u8) Error!void {
        e.d = d;
        e.ram = ram;
        std.debug.assert(ram.len >= e.ramBytes());
        try e.placeAll();
        const m = e.m;
        const s = &m.shape;
        if (s.tied and !e.plan.vectors and e.plan.ends and !e.still_there) try e.send(&m.table, null, .{ .card = e.table }, s.vocab, s.width);
        if (!s.tied and !e.plan.vectors and e.plan.ends and !e.still_there) try e.send(&m.out, null, .{ .card = e.out }, s.vocab, s.width);
        if (e.plan.ends) try e.d.put(e.last, std.mem.sliceAsBytes(m.last.gain));
        for (m.layers, e.layers, 0..) |*from, *to, l| {
            var all = e.matrices(l);
            while (all.next()) |x| {
                try e.check();
                if (!e.still_there) try e.send(&x.at.weight, x.at.source, if (l < e.plan.away) .{ .ram = ram[l * e.layer_bytes + x.offset ..] } else .{ .card = x.own.weight }, x.at.out, x.at.in);
                try e.d.put(x.own.bias, std.mem.sliceAsBytes(x.at.bias));
            }
            for (to.after, &from.after) |o, *x| try e.d.put(o, std.mem.sliceAsBytes(x.gain));
            inline for (.{ "first", "second", "q", "k" }) |name| try e.d.put(@field(to, name), std.mem.sliceAsBytes(@field(from, name).gain));
            if (from.still) |*x| inline for (.{ "sums", "rate", "step", "gain" }) |name| try e.d.put(@field(to.still.?, name), std.mem.sliceAsBytes(@field(x, name)));
        }
        const half = m.turns.len;
        const turns = e.words;
        for ([_][]const f64{ m.turns, m.near_turns }, e.turns) |by, to| {
            for (0..e.plan.most) |p| for (by, 0..) |t, i| {
                const angle = @as(f64, @floatFromInt(p)) * t;
                turns[(p * half + i) * 2] = @floatCast(@cos(angle) * m.turn_gain);
                turns[(p * half + i) * 2 + 1] = @floatCast(@sin(angle) * m.turn_gain);
            };
            try e.d.put(to, std.mem.sliceAsBytes(turns[0 .. e.plan.most * by.len * 2]));
        }
        if (s.experts > 0) {
            @memset(e.words[0..s.width], 1);
            try e.d.put(e.ones, std.mem.sliceAsBytes(e.words[0..s.width]));
            for (0..e.plan.most) |t| for (e.numbers[t * 3 ..][0..3], [_]usize{ t, t * s.used, (t + 1) * s.used }) |*o, x| {
                o.* = @intCast(x);
            };
            try e.d.put(e.own_answers, std.mem.sliceAsBytes(e.numbers[0 .. e.plan.most * 3]));
        }
        try e.forget();
        if (m.crew == null) return;
        for (e.numbers[0 .. m.rank / 16], 0..) |*x, i| x.* = @intCast(i);
        try e.d.put(e.places_from, std.mem.sliceAsBytes(e.numbers[0 .. m.rank / 16]));
        for (m.layers, e.layers) |*from, *to| for (&from.linear, &to.linear) |*x, *o| if (x.a != model.no_param) {
            try e.d.zero(o.all_a, matrixBytes(m.rank, x.in));
            try e.d.zero(o.all_b, matrixBytes(x.out, m.rank));
        };
    }
    /// After every change of a crew's adapters: their second halves also stand
    /// beside each other, so that one product does for all.
    pub fn join(e: *Engine) Error!void {
        const c = e.m.crew orelse return;
        for (e.m.layers, e.layers) |*from, *to| for (&from.linear, &to.linear) |*x, *o| if (x.a != model.no_param) for (c.ones, 0..) |*one, k| {
            // Each row as places of 16 numbers.
            const parts = lineOf(one.rank) / 16;
            try e.d.run(.remember, x.out * parts * 16, args(.{ e.params[x.b + k * c.each].w16, o.all_b, e.places_from + one.at / 16 * 4 }, .{ 16, parts, e.m.rank / 16 }, .{}));
        };
    }
    /// What each of a crew does in a product with its half: from its rows of
    /// `x` to its places in its rows of `out`. The places of others stay 0.
    fn ranksOf(e: *Engine, c: *const model.Crew, which: card.Team, param: u32, x: u64, line: usize, inner: usize, out: u64, n: usize) Error!void {
        const all = e.m.rank;
        try e.d.zero(out, matrixBytes(n + 1, all));
        for (c.shares) |*s| {
            const one = &c.ones[s.who];
            try e.multiply(which, .{ .rows = s.end - s.start, .cols = one.rank, .inner = inner, .x = x + s.start * line * 2, .x_line = line, .w = e.params[param + s.who * c.each].w16, .w_line = if (which == .product) line else lineOf(one.rank), .out = out + (s.start * all + one.at) * 2, .out_line = all, .scale = @floatCast(one.scale), .to = .brain });
        }
    }
    /// A frozen matrix, some rows at a time.
    fn send(e: *Engine, w: *const model.Weight(f32), source: ?matrix.Rows(f32), to: To, rows: usize, cols: usize) Error!void {
        if (rows == 0) return;
        const plain = switch (w.*) {
            .param => return,
            .plain => |r| r,
            .packed_rows => |p| return if (p.bytes.len > 0) e.store(to, 0, p.bytes) else e.pack(source.?, to, rows, cols, p.type),
        };
        try Common.sendPlain(e, plain, to, rows, cols);
    }
    fn pack(e: *Engine, from: matrix.Rows(f32), to: To, rows: usize, cols: usize, kind: quantize.Type) Error!void {
        const size = cols / 32 * kind.blockBytes();
        const some = e.stage.len / size;
        var row: usize = 0;
        while (row < rows) : (row += some) {
            const now: usize = @min(some, rows - row);
            var part = from;
            part.above += row;
            if (!load.pack(e.m.pool, part, now, cols, kind, e.stage)) return error.NotANumber;
            try e.store(to, row * size, e.stage[0 .. now * size]);
        }
    }

    // ── The optimizer ───────────────────────────────────────────────────

    /// After the weights have changed: DoRA's lengths.
    pub fn renew(e: *Engine) Error!void {
        @memset(e.top_known, false);
        try e.bringEyes();
        for (0..e.m.layers.len) |l| {
            var any = false;
            var all = e.matrices(l);
            while (all.next()) |x| any = any or x.at.length != model.no_param;
            if (!any) continue;
            try e.begin(l, .up);
            all = e.matrices(l);
            while (all.next()) |o| if (o.at.length != model.no_param) {
                const x = o.at;
                const r = e.m.rankOf(x);
                const w = try e.ready(&x.weight, e.storedOf(o), x.out, x.in, x.first);
                try e.d.run(.lengths, x.out, args(.{ w, e.params[x.a].w16, e.params[x.b].w16 + x.first * lineOf(r) * 2, o.own.now }, .{ x.in, r, lineOf(x.in), lineOf(r) }, .{e.m.scaleOf(x)}));
            };
            try e.end(l);
        }
    }
    /// The adapter as it is now is the start.
    pub fn keepStart(e: *Engine) Error!void {
        for (0..e.m.layers.len) |l| {
            var all = e.matrices(l);
            while (all.next()) |o| {
                const x = o.at;
                if (x.a == model.no_param) continue;
                for ([_]u32{ x.a, x.b }) |i| try e.convert(.f32, e.params[i].w, e.params[i].start, e.m.params[i].rows, e.m.params[i].cols, false);
                if (x.length == model.no_param) continue;
                // Nothing and y: a copy.
                const p = &e.params[x.length];
                try e.plus(0, p.w + x.first * 4, p.start + x.first * 4, x.out);
                try e.plus(0, o.own.now, o.own.now_start, x.out);
            }
        }
    }

    // ── Layers that wait in RAM ─────────────────────────────────────────

    /// A matrix of a layer: the host's words for it, and where it lies.
    const Of = struct {
        l: usize,
        /// Counted as `model.Layer.all` does.
        i: usize,
        at: *const model.Linear(f32),
        own: *Linear,
        offset: usize,
        /// For the dropout, as the host counts.
        place: usize,
    };
    const Each = struct {
        e: *Engine,
        l: usize,
        i: usize = 0,
        fn next(x: *Each) ?Of {
            if (x.i == model.module_count + x.e.more_offsets.len) return null;
            defer x.i += 1;
            return x.e.matrixAt(x.l, x.i);
        }
    };
    fn matrices(e: *Engine, l: usize) Each {
        return .{ .e = e, .l = l };
    }
    fn matrixAt(e: *Engine, l: usize, i: usize) Of {
        const from = &e.m.layers[l];
        const to = &e.layers[l];
        if (i < model.module_count) {
            const at = &from.linear[i];
            return .{ .l = l, .i = i, .at = at, .own = &to.linear[i], .offset = e.offsets[@intFromBool(from.still != null)][i], .place = (e.plan.before + l) * 16 + if (at.like) |x| @as(usize, @backingInt(x)) else i };
        }
        const k = i - model.module_count;
        if (k == 0) return .{ .l = l, .i = i, .at = &from.router, .own = &to.more[0], .offset = e.more_offsets[0], .place = 0 };
        const part: experts.Part = @fromBackingInt(@intCast((k - 1) % 3));
        const which = (k - 1) / 3;
        return .{ .l = l, .i = i, .at = &from.experts[which].linear[(k - 1) % 3], .own = &to.more[k], .offset = e.more_offsets[k], .place = experts.placeOf(&e.m.shape, e.plan.before + l, which, part) };
    }
    fn expertAt(e: *Engine, l: usize, which: usize, part: usize) Of {
        return e.matrixAt(l, model.module_count + 1 + which * 3 + part);
    }
    fn storedOf(e: *const Engine, x: Of) u64 {
        return if (x.l < e.plan.away) e.slots[e.slotOf(x.l)] + x.offset else x.own.weight;
    }

    // ── Parts of a layer ────────────────────────────────────────────────

    /// The matrix as the products read it.
    /// `first`: its first row in what learns.
    fn ready(e: *Engine, w: *const model.Weight(f32), stored: u64, rows: usize, cols: usize, first: usize) Error!u64 {
        switch (w.*) {
            .plain => return stored,
            .packed_rows => |p| {
                const all = args(.{ stored, e.wide }, .{}, .{});
                if (p.type == .q8_0) try e.d.run(.widen_8, rows * cols / 8, all) else try e.d.run(.widen, rows * cols / 8, all);
            },
            .param => |p| {
                if (e.table16 != 0 and p == e.m.table.param) return e.table16;
                try e.convert(.f32, e.params[p].w + first * cols * 4, e.wide, rows, cols, true);
            },
        }
        return e.wide;
    }
    fn rounds(e: *const Engine, at: *const model.Linear(f32)) bool {
        return e.plan.practise != null and !e.plainly and !at.exact;
    }
    /// The matrix of a layer; rounded together with its adapter when a format
    /// is practised.
    fn matrixOf(e: *Engine, x: Of) Error!u64 {
        const at = x.at;
        if (!e.rounds(at)) return e.ready(&at.weight, e.storedOf(x), at.out, at.in, at.first);
        const format = e.plan.practise.?;
        if (format.needsWhole()) try e.measureTop(x);
        const from, const kind, const added = try e.partsOf(x);
        const items = at.out * at.in / 16;
        if (format.block()) |t| {
            try e.d.run(.practise, items / 2, args(.{ from, added, e.wide }, .{ kind, @as(u32, if (t == .q4_0) 4 else 8) }, .{}));
            return e.wide;
        }
        const k = format.kind().?;
        const group: usize = if (k.group()) |n| n / 16 else at.in / 16;
        try e.d.run(.peaks, items, args(.{ from, added, e.peaks }, .{kind}, .{}));
        const way: u32 = switch (k.scales()) {
            .number => 1,
            .fp8 => 2,
            .power => 3,
        };
        try e.d.run(.spans, items / group, args(.{ e.peaks, e.spans, if (format.needsWhole()) e.topOf(x) else 0 }, .{ group, way }, .{k.codes().most()}));
        const codes: u32 = switch (k.codes()) {
            .fp8 => 0,
            .int8, .packed8 => 1,
            .packed4 => 2,
            .fp4 => 3,
        };
        try e.d.run(.squeeze, items, args(.{ from, added, e.spans, e.wide }, .{ kind, group, codes }, .{}));
        return e.wide;
    }
    /// Of each layer: q, k and v, gate and up, o, down, and then of each expert
    /// gate and up, and down.
    fn topsEach(e: *const Engine) usize {
        return 4 + 2 * @as(usize, e.m.shape.experts);
    }
    fn topPlace(e: *const Engine, x: Of) usize {
        const k: usize = if (x.i > model.module_count) blk: {
            const at = x.i - model.module_count - 1;
            break :blk 4 + at / 3 * 2 + @intFromBool(at % 3 == 2);
        } else switch (@as(model.Module, @fromBackingInt(@intCast(x.i)))) {
            .q_proj, .k_proj, .v_proj => 0,
            .gate_proj, .up_proj => 1,
            .o_proj => 2,
            // (the others are in models that cannot practise)
            else => 3,
        };
        return x.l * e.topsEach() + k;
    }
    fn topOf(e: *const Engine, x: Of) u64 {
        return e.tops + 4 * @as(u64, e.topPlace(x));
    }
    /// The largest number of a matrix and of those read together with it.
    fn measureTop(e: *Engine, x: Of) Error!void {
        const known = &e.top_known[e.topPlace(x)];
        if (known.*) return;
        var list: [3]usize = undefined;
        var count: usize = 0;
        if (x.i > model.module_count) {
            const k = (x.i - model.module_count - 1) % 3;
            if (k == 2) {
                list[0] = x.i;
                count = 1;
            } else {
                list[0] = x.i - k;
                list[1] = x.i - k + 1;
                count = 2;
            }
        } else for (@as(model.Module, @fromBackingInt(@intCast(x.i))).together()) |module| {
            list[count] = @backingInt(module);
            count += 1;
        }
        var rows: usize = 0;
        for (list[0..count]) |i| {
            const other = e.matrixAt(x.l, i);
            const at = other.at;
            if (at.out == 0) continue;
            const from, const kind, const added = try e.partsOf(other);
            try e.d.run(.peaks, at.out * at.in / 16, args(.{ from, added, e.peaks }, .{kind}, .{}));
            try e.d.run(.spans, at.out, args(.{ e.peaks, e.spans + 4 * rows, 0 }, .{ at.in / 16, 0 }, .{1}));
            rows += at.out;
        }
        try e.d.run(.spans, 1, args(.{ e.spans, e.topOf(x), 0 }, .{ rows, 0 }, .{1}));
        known.* = true;
    }
    /// Where the numbers of a matrix are, of which kind, and where that is
    /// what its adapter adds (0: it has none).
    fn partsOf(e: *Engine, x: Of) Error!struct { u64, u32, u64 } {
        const at = x.at;
        const adapter = at.a != model.no_param and e.with != .none;
        const r = e.m.rankOf(at);
        if (adapter) try e.multiply(.product_back, .{ .rows = at.out, .cols = at.in, .inner = r, .x = e.halfOf(at.b) + at.first * lineOf(r) * 2, .x_line = lineOf(r), .w = e.halfOf(at.a), .w_line = lineOf(at.in), .out = e.added, .out_line = at.in, .scale = e.m.scaleOf(at) });
        const learns = at.weight == .param;
        const from = if (learns) e.params[at.weight.param].w + at.first * at.in * 4 else e.storedOf(x);
        const kind: kernels.Type = if (learns) .f32 else .bf16;
        return .{ from, @backingInt(kind), if (adapter) e.added else 0 };
    }
    fn gainOf(e: *const Engine, x: *const model.Norm(f32), stored: u64) u64 {
        return if (x.param == model.no_param) stored else e.params[x.param].w;
    }
    /// x as the adapter sees it.
    fn droppedOf(e: *Engine, place: usize, in: usize, x: u64, n: usize, learn: ?*const model.Learn) Error!u64 {
        const p = if (learn) |k| k.dropout else 0;
        if (p == 0) return x;
        const key = Host.keyAt(learn.?.key, place);
        const line = lineOf(in);
        try e.d.run(.drop, n * line, args(.{ x, e.dropped }, .{ in, line, line, @backingInt(kernels.Type.bf16), 0, lower(key), upper(key), lower(limitOf(p)), upper(limitOf(p)) }, .{1 / (1 - p)}));
        return e.dropped;
    }
    fn halfOf(e: *const Engine, param: u32) u64 {
        return if (e.with == .start) e.params[param].start else e.params[param].w16;
    }
    /// y = x through the layer; x is bf16, y f32 without gaps or bf16.
    fn forwardLinear(e: *Engine, l: usize, module: model.Module, x: u64, y: u64, to: kernels.Type, ranks: u64, n: usize, learn: ?*const model.Learn) Error!void {
        return e.passLinear(e.matrixAt(l, @backingInt(module)), x, y, to, ranks, n, learn);
    }
    fn passLinear(e: *Engine, which: Of, x: u64, y: u64, to: kernels.Type, ranks: u64, n: usize, learn: ?*const model.Learn) Error!void {
        const at = which.at;
        const own = which.own;
        const line = lineOf(at.in);
        const r = e.m.rankOf(at);
        const thin = lineOf(r);
        const adapter = at.a != model.no_param and e.with != .none;
        if (adapter) if (e.m.crew) |c| try e.ranksOf(c, .product, at.a, x, line, at.in, ranks, n) else {
            const from = try e.droppedOf(which.place, at.in, x, n, learn);
            try e.multiply(.product, .{ .rows = n, .cols = r, .inner = at.in, .x = from, .x_line = line, .w = e.halfOf(at.a), .w_line = line, .out = ranks, .out_line = thin, .scale = e.m.scaleOf(at), .to = .brain });
        };
        const w = try e.matrixOf(which);
        const beside = adapter and !e.rounds(at);
        const bias = if (at.bias_param == model.no_param) own.bias else e.params[at.bias_param].w;
        const wide = if (to == .f32) at.out else lineOf(at.out);
        const sized = at.length != model.no_param and adapter;
        try e.multiply(.product, .{ .rows = n, .cols = at.out, .inner = at.in, .x = x, .x_line = line, .w = w, .w_line = line, .out = y, .out_line = wide, .to = if (to == .f32) .put else .brain, .bias = if (sized) 0 else bias, .x2 = ranks, .w2 = if (!beside) 0 else if (e.m.crew != null) own.all_b else e.halfOf(at.b) + at.first * thin * 2, .w2_line = thin, .inner2 = if (beside) r else 0 });
        if (!sized) return;
        const own_length = e.with == .own;
        try e.d.run(.sized, n * wide, args(.{ y, (if (own_length) e.params[at.length].w else e.params[at.length].start) + at.first * 4, if (own_length) own.now else own.now_start, bias, y }, .{ at.out, wide, @backingInt(to) }, .{}));
    }
    /// dx = (dx +) the pull through the layer; its own gradients as well.
    /// x and dy are bf16, dx f32.
    fn backLinear(e: *Engine, l: usize, module: model.Module, x: u64, pull_16: u64, dx: u64, add: bool, ranks: u64, n: usize, learn: *const model.Learn) Error!void {
        return e.pullLinear(e.matrixAt(l, @backingInt(module)), x, pull_16, dx, add, ranks, n, learn);
    }
    fn pullLinear(e: *Engine, which: Of, x: u64, pull_16: u64, dx: u64, add: bool, ranks: u64, n: usize, learn: *const model.Learn) Error!void {
        const at = which.at;
        const in = lineOf(at.in);
        const out = lineOf(at.out);
        const r = e.m.rankOf(at);
        const thin = lineOf(r);
        const adapter = at.a != model.no_param;
        const keep = learn.dropout == 0;
        std.debug.assert(keep or !e.rounds(at));
        const w = try e.matrixOf(which);
        const beside = adapter and !e.rounds(at);
        // Its rows of the second half.
        const half = if (adapter) e.params[at.b].w16 + at.first * thin * 2 else 0;
        var dy = pull_16;
        if (at.length != model.no_param) {
            const now = which.own.now;
            const o = &e.params[at.length];
            const from_row = at.first * 4;
            try e.multiply(.product, .{ .rows = n, .cols = at.out, .inner = at.in, .x = x, .x_line = in, .w = w, .w_line = in, .out = e.sized[0], .out_line = out, .to = .brain, .x2 = ranks, .w2 = if (beside) half else 0, .w2_line = thin, .inner2 = if (beside) r else 0 });
            try e.d.run(.column_products, at.out, args(.{ e.sized[0], dy, now, o.g + from_row }, .{ out, n }, .{}));
            try e.d.run(.sized, n * out, args(.{ dy, o.w + from_row, now, 0, e.sized[1] }, .{ at.out, out, @backingInt(kernels.Type.bf16) }, .{}));
            dy = e.sized[1];
        }
        if (adapter) if (e.m.crew) |c| {
            try e.ranksOf(c, .product_back, at.b, dy, out, at.out, e.ranks16, n);
            for (c.shares) |*s| {
                const one = &c.ones[s.who];
                const rows = s.end - s.start;
                const from = (s.start * r + one.at) * 2;
                try e.multiply(.product_grad, .{ .rows = at.out, .cols = one.rank, .inner = rows, .x = dy + s.start * out * 2, .x_line = out, .w = ranks + from, .w_line = r, .out = e.params[at.b + s.who * c.each].g, .out_line = one.rank, .to = .add });
                try e.multiply(.product_grad, .{ .rows = one.rank, .cols = at.in, .inner = rows, .x = e.ranks16 + from, .x_line = r, .w = x + s.start * in * 2, .w_line = in, .out = e.params[at.a + s.who * c.each].g, .out_line = at.in, .to = .add });
            }
        } else {
            const a = &e.params[at.a];
            const b = &e.params[at.b];
            // The forward pass put the adapter's scale into `ranks`.
            try e.multiply(.product_grad, .{ .rows = at.out, .cols = r, .inner = n, .x = dy, .x_line = out, .w = ranks, .w_line = thin, .out = b.g + at.first * r * 4, .out_line = r, .to = .add });
            try e.multiply(.product_back, .{ .rows = n, .cols = r, .inner = at.out, .x = dy, .x_line = out, .w = half, .w_line = thin, .out = e.ranks16, .out_line = thin, .scale = e.m.scaleOf(at), .to = .brain });
            const from = try e.droppedOf(which.place, at.in, x, n, learn);
            try e.multiply(.product_grad, .{ .rows = r, .cols = at.in, .inner = n, .x = e.ranks16, .x_line = thin, .w = from, .w_line = in, .out = a.g, .out_line = at.in, .to = .add });
        };
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = at.out, .x = dy, .x_line = out, .w = w, .w_line = in, .out = dx, .out_line = at.in, .to = if (add) .add else .put, .x2 = e.ranks16, .w2 = if (!beside) 0 else if (e.m.crew != null) which.own.all_a else e.params[at.a].w16, .w2_line = in, .inner2 = if (beside and keep) r else 0 });
        if (at.weight == .param) try e.multiply(.product_grad, .{ .rows = at.out, .cols = at.in, .inner = n, .x = dy, .x_line = out, .w = x, .w_line = in, .out = e.params[at.weight.param].g + at.first * at.in * 4, .out_line = at.in, .to = .add });
        if (at.bias_param != model.no_param) try e.d.run(.column_sums, at.out, args(.{ pull_16, e.params[at.bias_param].g }, .{ out, n }, .{}));
        if (!adapter or keep) return;
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = r, .x = e.ranks16, .x_line = thin, .w = e.params[at.a].w16, .w_line = in, .out = e.dropped_back, .out_line = at.in });
        const p = learn.dropout;
        const key = Host.keyAt(learn.key, which.place);
        try e.d.run(.drop, n * at.in, args(.{ e.dropped_back, dx }, .{ at.in, at.in, at.in, @backingInt(kernels.Type.f32), 1, lower(key), upper(key), lower(limitOf(p)), upper(limitOf(p)) }, .{1 / (1 - p)}));
    }
    /// dx = (dx +) the pull through the norm; the gain's own as well.
    fn backNorm(e: *Engine, at: *const model.Norm(f32), stored: u64, x: u64, width: usize, rows: usize, dy: u64, dx: u64, add: bool) Error!void {
        try Common.normBack(e, x, e.gainOf(at, stored), width, rows, dy, dx, add);
        if (at.param != model.no_param) try e.d.run(.gain_sum, width, args(.{ x, e.rms, dy, e.params[at.param].g }, .{ width, rows }, .{}));
    }
    fn turnsNow(e: *const Engine, near: bool) u64 {
        return if (e.by_token) e.own_turns else e.turns[@intFromBool(near and e.m.near_turns.len > 0)];
    }
    /// What each token sees.
    fn seenNow(e: *const Engine, near: bool) u64 {
        return if (near and e.near_segments != 0) e.near_segments else e.segments;
    }
    /// Texts side by side are to the attention one short text with so many
    /// more heads: the numbers lie in memory that way already.
    fn headsOf(e: *const Engine, heads: usize) usize {
        return heads * @max(1, e.beside);
    }
    /// `turns`: 0 when nothing is turned.
    fn sort(e: *Engine, x: u64, out: u64, heads_each: usize, all: usize, turns: u64) Error!void {
        const heads = e.headsOf(heads_each);
        const n = all / @max(1, e.beside);
        try e.d.run(.sort, heads * n * e.lanes, args(.{ x, turns, e.segments, out }, .{ e.m.shape.head, heads, n, e.lanes, 0, 2 * e.m.turns.len, @intFromBool(e.by_token) }, .{}));
    }
    fn turnBack(e: *Engine, x: u64, out: u64, heads_each: usize, all: usize, kind: kernels.Type, turns: u64) Error!void {
        const heads = e.headsOf(heads_each);
        const n = all / @max(1, e.beside);
        const size = heads * e.m.shape.head;
        const line = if (kind == .f32) size else lineOf(size);
        try e.d.run(.turn_back, n * line, args(.{ x, turns, e.segments, out }, .{ e.m.shape.head, heads, @backingInt(kind), line, 2 * e.m.turns.len, @intFromBool(e.by_token) }, .{}));
    }
    fn attend(e: *Engine, which: enum { forward, queries, keys }, tokens: usize, p: [8]u64) Error!void {
        const s = &e.m.shape;
        if (e.whole) return switch (which) {
            .forward => e.lookWhole(tokens, p),
            .queries => e.pullWhole(tokens, p),
            // Both at once.
            .keys => {},
        };
        const n = tokens / @max(1, e.beside);
        var a = args(.{}, .{ n, e.headsOf(s.heads), s.heads / s.groups, s.head, @intFromBool(e.beside > 0) }, .{s.looks()});
        a.p = p;
        const big = e.lanes == 128;
        const heads = e.headsOf(if (which == .keys) s.groups else s.heads);
        try e.d.team(switch (which) {
            .forward => if (big) .attend_128 else .attend_64,
            .queries => if (big) .queries_back_128 else .queries_back_64,
            .keys => if (big) .keys_back_128 else .keys_back_64,
        }, teams.attentionBlocks(heads, n), 64 * n * e.lanes * @as(usize, switch (which) {
            .forward => 2,
            .queries => 4,
            .keys => 4 * s.heads / s.groups,
        }), a);
    }

    fn rootOf(e: *const Engine) f64 {
        return e.m.shape.looks();
    }
    /// The scores of a head. `p`: q, k as the threads of a block take them.
    fn scoresOf(e: *Engine, head: usize, n: usize, p: *const [8]u64) Error!void {
        const s = &e.m.shape;
        const line = 2 * n * e.lanes;
        try e.multiply(.product, .{ .rows = n, .cols = n, .inner = s.head, .x = p[0] + head * line, .x_line = e.lanes, .w = p[1] + head * s.groups / s.heads * line, .w_line = e.lanes, .out = e.tables[0], .out_line = n });
        if (s.look_cap > 0) try e.d.run(.bound, n * n, args(.{e.tables[0]}, .{}, .{ s.looks(), s.look_cap }));
    }
    fn lookWhole(e: *Engine, n: usize, p: [8]u64) Error!void {
        const s = &e.m.shape;
        const thin = lineOf(n);
        for (0..s.heads) |head| {
            const log = p[4] + head * n * 4;
            try e.scoresOf(head, n, &p);
            try e.d.run(.tops, n, args(.{ e.tables[0], p[5], log }, .{n}, .{e.rootOf()}));
            try e.d.run(.shares, n * thin, args(.{ e.tables[0], p[5], log, e.thin[0] }, .{ n, thin }, .{e.rootOf()}));
            try e.multiply(.product_back, .{ .rows = n, .cols = s.head, .inner = n, .x = e.thin[0], .x_line = thin, .w = p[2] + head * s.groups / s.heads * 2 * n * e.lanes, .w_line = e.lanes, .out = p[3] + head * s.head * 4, .out_line = s.heads * s.head });
        }
    }
    /// From the pull on what was seen to those on queries, keys and values.
    fn pullWhole(e: *Engine, n: usize, p: [8]u64) Error!void {
        const s = &e.m.shape;
        const thin = lineOf(n);
        const wide = s.heads * s.head;
        const narrow = s.groups * s.head;
        const line = 2 * n * e.lanes;
        const factor = e.rootOf();
        for ([_]u64{ e.dk, e.dv }) |x| try e.d.zero(x, n * narrow * 4);
        for (0..s.heads) |head| {
            const group = head * s.groups / s.heads;
            const q = p[0] + head * line;
            const k = p[1] + group * line;
            const v = p[2] + group * line;
            const dy = p[3] + head * line;
            const pulls = e.tables[1];
            // The log of the sums, and behind them the means.
            const about = p[4] + head * n * 8;
            try e.scoresOf(head, n, &p);
            try e.multiply(.product, .{ .rows = n, .cols = n, .inner = s.head, .x = dy, .x_line = e.lanes, .w = v, .w_line = e.lanes, .out = pulls, .out_line = n });
            try e.d.run(.tops, n, args(.{ e.tables[0], p[5], about }, .{n}, .{factor}));
            try e.d.run(.shares, n * thin, args(.{ e.tables[0], p[5], about, e.thin[0] }, .{ n, thin }, .{factor}));
            try e.d.run(.pull_means, n, args(.{ e.tables[0], p[5], about, pulls, about + n * 4 }, .{n}, .{factor}));
            try e.d.run(.score_pulls, n * thin, args(.{ e.tables[0], p[5], about, pulls, about + n * 4, e.thin[1] }, .{ n, thin }, .{ factor, s.look_cap }));
            try e.multiply(.product_back, .{ .rows = n, .cols = s.head, .inner = n, .x = e.thin[1], .x_line = thin, .w = k, .w_line = e.lanes, .out = e.dq + head * s.head * 4, .out_line = wide });
            try e.multiply(.product_grad, .{ .rows = n, .cols = s.head, .inner = n, .x = e.thin[1], .x_line = thin, .w = q, .w_line = e.lanes, .out = e.dk + group * s.head * 4, .out_line = narrow, .to = .add });
            try e.multiply(.product_grad, .{ .rows = n, .cols = s.head, .inner = n, .x = e.thin[0], .x_line = thin, .w = dy, .w_line = e.lanes, .out = e.dv + group * s.head * 4, .out_line = narrow, .to = .add });
        }
    }

    fn gate(e: *Engine, w: *const Work, n: usize) Error!void {
        try e.d.run(.gate, n * lineOf(e.m.shape.inner), args(.{ w.g, w.u, e.z }, .{@intFromBool(e.m.shape.bend == .gelu)}, .{}));
    }

    // ── Experts ─────────────────────────────────────────────────────────

    /// What the experts read, a row for each answer.
    fn gatherAsked(e: *Engine, w: *const Work, n: usize) Error!void {
        const s = &e.m.shape;
        const c = &w.side.?.choice;
        const line = lineOf(s.width);
        for (0..s.used) |k| for (0..n) |t| {
            e.lists[k * n + t] = c.answers[t * s.used + k];
        };
        try e.d.put(e.lists_at, std.mem.sliceAsBytes(e.lists[0 .. n * s.used]));
        for (0..s.used) |k| try e.d.run(.remember, n * line, args(.{ w.h2, e.asked_x, e.lists_at + k * n * 4 }, .{ line, n, n * s.used }, .{}));
    }
    /// The answers in `given` are added up by token, in `to`.
    fn addAnswers(e: *Engine, c: *const experts.Choice, to: u64, n: usize) Error!void {
        const s = &e.m.shape;
        try e.d.zero(to, n * s.width * 4);
        try e.d.put(e.lists_at, std.mem.sliceAsBytes(c.answers[0 .. n * s.used]));
        try e.d.run(.give, n * s.width, args(.{ e.given, e.lists_at, e.own_answers, to }, .{s.width}, .{}));
    }
    /// y = what the experts answer to w.h2. The host reads the scores and
    /// chooses; the experts that nobody asked are not started.
    fn forwardExperts(e: *Engine, l: usize, w: *const Work, n: usize, y: u64, learn: ?*const model.Learn) Error!void {
        const s = &e.m.shape;
        const side = w.side.?;
        const c = &side.choice;
        const all = n * s.used;
        const line = lineOf(s.width) * 2;
        const inner = lineOf(s.inner) * 2;
        const thin = lineOf(e.m.expert_rank) * 2;
        try e.passLinear(e.matrixAt(l, model.module_count), w.h2, e.routes, .f32, 0, n, null);
        const found = e.words[0 .. n * s.experts];
        try e.d.get(std.mem.sliceAsBytes(found), e.routes);
        experts.Experts(f32).choose(e.m, found, c, e.words[n * s.experts ..], side.shares, n);
        try e.d.put(w.shares, std.mem.sliceAsBytes(side.shares[0..all]));
        try e.gatherAsked(w, n);
        for (0..s.experts) |x| {
            const from: usize = c.begins[x];
            const count = c.begins[x + 1] - from;
            if (count == 0) continue;
            for ([_]u64{ w.g, w.u }, 0..) |to, k| try e.passLinear(e.expertAt(l, x, k), e.asked_x + from * line, to + from * inner, .bf16, w.expert_ranks[k] + from * thin, count, learn);
        }
        try e.gate(w, all);
        for (0..s.experts) |x| {
            const from: usize = c.begins[x];
            const count = c.begins[x + 1] - from;
            if (count == 0) continue;
            try e.passLinear(e.expertAt(l, x, 2), e.z + from * inner, e.given + from * s.width * 4, .f32, w.expert_ranks[2] + from * thin, count, learn);
        }
        try e.d.run(.scaled, all * s.width, args(.{ e.given, w.shares, e.ones, e.given }, .{ s.width, @backingInt(kernels.Type.f32), s.width }, .{}));
        try e.addAnswers(c, y, n);
    }
    /// dh = the pull through the experts and the router, from that on their
    /// sum (f32).
    fn backExperts(e: *Engine, l: usize, w: *const Work, n: usize, pull_on: u64, learn: *const model.Learn) Error!void {
        const s = &e.m.shape;
        const side = w.side.?;
        const c = &side.choice;
        const all = n * s.used;
        const line = lineOf(s.width);
        const inner = lineOf(s.inner);
        const thin = lineOf(e.m.expert_rank) * 2;
        try e.d.put(e.lists_at, std.mem.sliceAsBytes(c.tokens[0..all]));
        try e.take(pull_on, e.lists_at, e.given, all);
        try e.d.run(.scaled, all * line, args(.{ e.given, w.shares, e.ones, e.given16 }, .{ s.width, @backingInt(kernels.Type.bf16), line }, .{}));
        try e.gate(w, all);
        for (0..s.experts) |x| {
            const from: usize = c.begins[x];
            const count = c.begins[x + 1] - from;
            if (count == 0) continue;
            try e.pullLinear(e.expertAt(l, x, 2), e.z + from * inner * 2, e.given16 + from * line * 2, e.dz + from * s.inner * 4, false, w.expert_ranks[2] + from * thin, count, learn);
        }
        // An answer is linear in z: this is its share times the pull along it.
        try e.d.run(.means, all, args(.{ e.dz, e.z, w.shares, e.worths }, .{ s.inner, 1, all, inner }, .{}));
        try e.d.run(.gate_back, all * inner, args(.{ w.g, w.u, e.dz, e.d16[0], e.d16[1] }, .{ s.inner, inner, 0, @intFromBool(s.bend == .gelu) }, .{}));
        try e.gatherAsked(w, n);
        for (0..s.experts) |x| {
            const from: usize = c.begins[x];
            const count = c.begins[x + 1] - from;
            if (count == 0) continue;
            for (e.d16, 0..) |d, k| try e.pullLinear(e.expertAt(l, x, k), e.asked_x + from * line * 2, d + from * inner * 2, e.given + from * s.width * 4, k > 0, w.expert_ranks[k] + from * thin, count, learn);
        }
        try e.addAnswers(c, e.dh, n);
        const pairs = e.words[0 .. all * 2];
        try e.d.get(std.mem.sliceAsBytes(pairs), e.worths);
        for (0..all) |i| pairs[i] = pairs[2 * i + 1];
        const found = e.words[all..][0 .. n * s.experts];
        experts.routerPulls(f32, s, c, side.shares, pairs[0..all], found, n);
        try e.d.put(e.routes, std.mem.sliceAsBytes(found));
        try e.convert(.f32, e.routes, e.d16[0], n, s.experts, false);
        var plain = learn.*;
        plain.dropout = 0;
        try e.pullLinear(e.matrixAt(l, model.module_count), w.h2, e.d16[0], e.dh, true, 0, n, &plain);
    }

    // ── A layer ─────────────────────────────────────────────────────────

    /// to = x + what a half of the layer made of it, which stands where
    /// `madeAt` says.
    fn addHalf(e: *Engine, half: usize, l: usize, w: *const Work, n: usize, x: u64, y: u64, to: u64) Error!void {
        const s = &e.m.shape;
        const after = &e.m.layers[l].after[half];
        if (after.there()) try e.forwardNorm(w.made[half], e.gainOf(after, e.layers[l].after[half]), s.width, n, y, .f32);
        if (s.half_gain == 1) return e.plus(x, y, to, n * s.width);
        try e.d.run(.plus, n * s.width, args(.{ x, y, to }, .{1}, .{s.half_gain}));
    }
    fn madeAt(e: *const Engine, half: usize, l: usize, w: *const Work, y: u64) u64 {
        return if (e.m.layers[l].after[half].there()) w.made[half] else y;
    }
    /// The pull (f32) on what a half made, from that on the sum, in dx.
    fn apart(e: *Engine, half: usize, l: usize, w: *const Work, n: usize) Error!u64 {
        const s = &e.m.shape;
        const after = &e.m.layers[l].after[half];
        var on = e.dx;
        if (s.half_gain != 1) {
            try e.d.run(.plus, n * s.width, args(.{ 0, on, e.d_half[0] }, .{1}, .{s.half_gain}));
            on = e.d_half[0];
        }
        if (!after.there()) return on;
        try e.backNorm(after, e.layers[l].after[half], w.made[half], s.width, n, on, e.d_half[1], false);
        return e.d_half[1];
    }

    fn forwardLayer(e: *Engine, l: usize, w: *const Work, n: usize, x: u64, y: u64, learn: ?*const model.Learn) Error!void {
        const s = &e.m.shape;
        const at = &e.m.layers[l];
        const own = &e.layers[l];
        try e.forwardNorm(x, e.gainOf(&at.first, own.first), s.width, n, w.h, .bf16);
        const last: model.Module = if (at.still != null) .out_proj else .o_proj;
        const first_made = e.madeAt(0, l, w, y);
        const second_made = e.madeAt(1, l, w, y);
        if (at.still != null) try e.forwardDelta(l, w, n, learn) else try e.forwardHeads(l, w, n, learn);
        try e.forwardLinear(l, last, w.seen, first_made, .f32, w.ranks[@backingInt(last)], n, learn);
        try e.addHalf(0, l, w, n, x, y, w.mid);
        try e.forwardNorm(w.mid, e.gainOf(&at.second, own.second), s.width, n, w.h2, .bf16);
        if (s.experts > 0) try e.forwardExperts(l, w, n, second_made, learn) else {
            try e.forwardLinear(l, .gate_proj, w.h2, w.g, .bf16, w.ranks[4], n, learn);
            try e.forwardLinear(l, .up_proj, w.h2, w.u, .bf16, w.ranks[5], n, learn);
            try e.gate(w, n);
            try e.forwardLinear(l, .down_proj, e.z, second_made, .f32, w.ranks[6], n, learn);
        }
        try e.addHalf(1, l, w, n, w.mid, y, y);
    }
    /// w.seen = what the heads see in w.h.
    fn forwardHeads(e: *Engine, l: usize, w: *const Work, n: usize, learn: ?*const model.Learn) Error!void {
        const s = &e.m.shape;
        const at = &e.m.layers[l];
        const own = &e.layers[l];
        const size = s.heads * s.head;
        const turns = e.turnsNow(at.near);
        const q = if (s.qk_norm) w.q0 else e.y[0];
        const k = if (s.qk_norm) w.k0 else e.y[0];
        try e.forwardLinear(l, .q_proj, w.h, if (s.gated) e.y[1] else q, .f32, w.ranks[0], n, learn);
        if (s.gated) for ([_]u64{ q, w.gates }, [_]kernels.Type{ .f32, .bf16 }, 0..) |to, kind, i| {
            try e.d.run(.columns, n * size, args(.{ e.y[1], to }, .{ s.head, 2 * s.head, i * s.head, @backingInt(kind) }, .{}));
        };
        if (s.qk_norm) try e.forwardNorm(q, e.gainOf(&at.q, own.q), s.head, n * s.heads, e.y[0], .f32);
        try e.sort(e.y[0], w.q, s.heads, n, turns);
        try e.forwardLinear(l, .k_proj, w.h, k, .f32, w.ranks[1], n, learn);
        if (s.qk_norm) try e.forwardNorm(k, e.gainOf(&at.k, own.k), s.head, n * s.groups, e.y[0], .f32);
        try e.sort(e.y[0], w.k, s.groups, n, turns);
        try e.forwardLinear(l, .v_proj, w.h, e.y[0], .f32, w.ranks[2], n, learn);
        try e.sort(e.y[0], w.v, s.groups, n, 0);
        const offset = l * e.places * s.groups * e.lanes * 2;
        if (e.recall != null) for ([_]u64{ w.k, w.v }, [_]u64{ e.keys, e.known }) |from, to| {
            try e.d.run(.remember, s.groups * n * e.lanes, args(.{ from, to + offset, e.places_at }, .{ e.lanes, n, e.places }, .{}));
        };
        if (e.recall != null and e.recall.?.runs.len > 0) {
            const longest = e.plan.answers.longest;
            try e.d.team(.recall, s.heads * n, longest * s.head * 2, args(.{ w.q, e.keys + offset, e.known + offset, e.seen32, e.runs, e.recall_room }, .{ n, s.heads, s.heads / s.groups, s.head, e.lanes, e.places, longest }, .{s.looks()}));
        } else try e.attend(.forward, n, .{ w.q, w.k, w.v, e.seen32, w.log, e.seenNow(at.near), 0, 0 });
        try e.convert(.f32, e.seen32, if (s.gated) w.core else w.seen, n, size, false);
        if (s.gated) try e.d.run(.shut, n * size, args(.{ w.core, w.gates, w.seen }, .{}, .{}));
    }

    // ── Layers with a state ─────────────────────────────────────────────

    /// The numbers that the kernels around the teams take.
    fn unitArgs(e: *const Engine, n: usize, p: anytype) card.Args {
        const x = &e.m.shape.delta;
        return args(p, .{ x.key, 2 * x.keys, x.mixed(), n, 2 * x.keys * x.key }, .{1 / @sqrt(@as(f64, @floatFromInt(x.key)))});
    }
    /// The rule over the whole line; the states go to `marks` if that is not 0.
    fn rule(e: *Engine, l: usize, w: *const Work, n: usize, marks: u64) Error!void {
        const x = &e.m.shape.delta;
        const own = &e.layers[l].still.?;
        try e.d.run(.short, n * x.mixed(), args(.{ w.mixed, own.sums, e.segments, e.summed }, .{ x.mixed(), x.kernel, lineOf(x.mixed()) }, .{}));
        try e.d.run(.unit_lengths, n * 2 * x.keys, e.unitArgs(n, .{ e.summed, e.unit_by }));
        try e.d.run(.units, n * 2 * x.keys * teams.still_keys, e.unitArgs(n, .{ e.summed, e.unit_by, e.units }));
        try e.d.run(.rates, n * x.values, args(.{ w.small[0], w.small[1], own.rate, own.step, e.rates }, .{ x.values, n }, .{}));
        try e.d.team(.still, teams.stillBlocks(x.values, x.value), e.stillWork(n), args(.{ e.units, e.summed, e.rates, e.seen32, e.segments, marks }, e.stillSizes(n), .{}));
    }
    fn stillSizes(e: *const Engine, n: usize) [6]usize {
        const x = &e.m.shape.delta;
        return .{ n, x.keys, x.values, x.value, x.mixed(), 2 * x.keys * x.key };
    }
    /// As if in products, which the tensor cores make many times faster.
    fn stillWork(_: *const Engine, n: usize) usize {
        return n * teams.still_keys * teams.still_columns * 16;
    }
    /// w.seen = what the state gives for w.h.
    fn forwardDelta(e: *Engine, l: usize, w: *const Work, n: usize, learn: ?*const model.Learn) Error!void {
        const x = &e.m.shape.delta;
        try e.forwardLinear(l, .in_proj_qkv, w.h, w.mixed, .bf16, w.ranks[@backingInt(model.Module.in_proj_qkv)], n, learn);
        try e.forwardLinear(l, .in_proj_z, w.h, w.zed, .bf16, w.ranks[@backingInt(model.Module.in_proj_z)], n, learn);
        try e.forwardLinear(l, .in_proj_a, w.h, w.small[0], .f32, w.ranks[@backingInt(model.Module.in_proj_a)], n, learn);
        try e.forwardLinear(l, .in_proj_b, w.h, w.small[1], .f32, w.ranks[@backingInt(model.Module.in_proj_b)], n, learn);
        try e.rule(l, w, n, 0);
        try e.forwardNorm(e.seen32, e.layers[l].still.?.gain, x.value, n * x.values, e.d16[1], .bf16);
        try e.d.run(.gate, n * x.out(), args(.{ w.zed, e.d16[1], w.seen }, .{}, .{}));
    }
    /// From the pull on w.seen, in dseen, to that on w.h, in dh.
    fn backDelta(e: *Engine, l: usize, w: *const Work, n: usize, learn: *const model.Learn) Error!void {
        const x = &e.m.shape.delta;
        const own = &e.layers[l].still.?;
        const rows = 2 * x.keys;
        const blocks = teams.stillSlices(x.value);
        const d = e.d16;
        // Once more, now with the states.
        try e.rule(l, w, n, e.state);
        try e.forwardNorm(e.seen32, own.gain, x.value, n * x.values, d[1], .bf16);
        try e.d.run(.gate_back, n * x.out(), args(.{ w.zed, d[1], e.dseen, d[0], e.y[0] }, .{ x.out(), x.out(), 1 }, .{}));
        try e.normBack(e.seen32, own.gain, x.value, n * x.values, e.y[0], e.y[1], false);
        try e.backLinear(l, .in_proj_z, w.h, d[0], e.dh, false, w.ranks[@backingInt(model.Module.in_proj_z)], n, learn);
        try e.d.team(.still_back, teams.stillBlocks(x.values, x.value), 4 * e.stillWork(n), args(.{ e.units, e.summed, e.rates, e.y[1], e.segments, e.state, e.d_state, e.d_summed }, e.stillSizes(n), .{}));
        try e.d.run(.unit_sums, n * rows * teams.still_keys, args(.{ e.d_state, e.d_units }, .{ rows, x.values, blocks, n }, .{}));
        try e.d.run(.unit_along, n * rows, e.unitArgs(n, .{ e.summed, e.unit_by, e.d_units, e.unit_along }));
        try e.d.run(.unit_back, n * rows * x.key, e.unitArgs(n, .{ e.summed, e.unit_by, e.d_units, e.unit_along, e.d_summed }));
        const line = lineOf(x.mixed());
        try e.d.run(.short_pull, n * x.mixed(), args(.{ w.mixed, own.sums, e.segments, e.d_summed }, .{ x.mixed(), x.kernel, line }, .{}));
        try e.d.run(.short_back, n * line, args(.{ e.d_summed, own.sums, e.segments, d[0] }, .{ x.mixed(), x.kernel, line }, .{}));
        try e.backLinear(l, .in_proj_qkv, w.h, d[0], e.dh, true, w.ranks[@backingInt(model.Module.in_proj_qkv)], n, learn);
        const thin = lineOf(x.values);
        const sums = e.d_state + 8 * teams.still_keys * teams.stillBlocks(x.values, x.value) * n;
        try e.d.run(.rates_back, n * thin, args(.{ w.small[0], own.rate, own.step, e.rates, sums, d[0], d[1] }, .{ x.values, n, blocks, thin }, .{}));
        try e.backLinear(l, .in_proj_a, w.h, d[0], e.dh, true, w.ranks[@backingInt(model.Module.in_proj_a)], n, learn);
        try e.backLinear(l, .in_proj_b, w.h, d[1], e.dh, true, w.ranks[@backingInt(model.Module.in_proj_b)], n, learn);
    }
    /// dx holds the pull on the output and then that on the input.
    fn backLayer(e: *Engine, l: usize, w: *const Work, n: usize, learn: *const model.Learn) Error!void {
        const s = &e.m.shape;
        const at = &e.m.layers[l];
        const own = &e.layers[l];
        const size = s.heads * s.head;
        const narrow = s.groups * s.head;
        const second = try e.apart(1, l, w, n);
        if (s.experts > 0) try e.backExperts(l, w, n, second, learn) else {
            try e.convert(.f32, second, e.d16[0], n, s.width, false);
            try e.gate(w, n);
            try e.backLinear(l, .down_proj, e.z, e.d16[0], e.dz, false, w.ranks[6], n, learn);
            const line = lineOf(s.inner);
            try e.d.run(.gate_back, n * line, args(.{ w.g, w.u, e.dz, e.d16[0], e.d16[1] }, .{ s.inner, line, 0, @intFromBool(s.bend == .gelu) }, .{}));
            try e.backLinear(l, .gate_proj, w.h2, e.d16[0], e.dh, false, w.ranks[4], n, learn);
            try e.backLinear(l, .up_proj, w.h2, e.d16[1], e.dh, true, w.ranks[5], n, learn);
        }
        try e.backNorm(&at.second, own.second, w.mid, s.width, n, e.dh, e.dx, true);
        // The other half.
        try e.convert(.f32, try e.apart(0, l, w, n), e.d16[0], n, s.width, false);
        if (at.still != null) {
            try e.backLinear(l, .out_proj, w.seen, e.d16[0], e.dseen, false, w.ranks[@backingInt(model.Module.out_proj)], n, learn);
            try e.backDelta(l, w, n, learn);
            return e.backNorm(&at.first, own.first, e.between[l], s.width, n, e.dh, e.dx, true);
        }
        try e.backLinear(l, .o_proj, w.seen, e.d16[0], e.dseen, false, w.ranks[3], n, learn);
        if (s.gated) try e.d.run(.shut_back, n * size, args(.{ w.core, w.gates, e.dseen, e.d_gates }, .{}, .{}));
        // A wide head works its means out itself.
        if (!e.whole) {
            const many = @max(1, e.beside);
            try e.d.run(.means, s.heads * n, args(.{ e.dseen, if (s.gated) w.core else w.seen, w.log, e.about }, .{ s.head, s.heads * many, n / many, lineOf(size) * many }, .{}));
        }
        try e.sort(e.dseen, e.d_heads, s.heads, n, 0);
        const turns = e.turnsNow(at.near);
        const sees = e.seenNow(at.near);
        try e.attend(.queries, n, .{ w.q, w.k, w.v, e.d_heads, e.about, sees, e.dq, 0 });
        try e.attend(.keys, n, .{ w.q, w.k, w.v, e.d_heads, e.about, sees, e.dk, e.dv });
        const d = e.d16[0];
        if (s.qk_norm) {
            try e.turnBack(e.dq, e.y[0], s.heads, n, .f32, turns);
            try e.backNorm(&at.q, own.q, w.q0, s.head, n * s.heads, e.y[0], e.y[1], false);
            if (!s.gated) try e.convert(.f32, e.y[1], d, n, size, false);
        } else try e.turnBack(e.dq, if (s.gated) e.y[1] else d, s.heads, n, if (s.gated) .f32 else .bf16, turns);
        if (s.gated) try e.d.run(.join, n * 2 * size, args(.{ e.y[1], e.d_gates, d }, .{s.head}, .{}));
        try e.backLinear(l, .q_proj, w.h, d, e.dh, false, w.ranks[0], n, learn);
        if (s.qk_norm) {
            try e.turnBack(e.dk, e.y[0], s.groups, n, .f32, turns);
            try e.backNorm(&at.k, own.k, w.k0, s.head, n * s.groups, e.y[0], e.y[1], false);
            try e.convert(.f32, e.y[1], d, n, narrow, false);
        } else try e.turnBack(e.dk, d, s.groups, n, .bf16, turns);
        try e.backLinear(l, .k_proj, w.h, d, e.dh, true, w.ranks[1], n, learn);
        try e.convert(.f32, e.dv, d, n, narrow, false);
        try e.backLinear(l, .v_proj, w.h, d, e.dh, true, w.ranks[2], n, learn);
        try e.backNorm(&at.first, own.first, e.between[l], s.width, n, e.dh, e.dx, true);
    }

    // ── The whole ───────────────────────────────────────────────────────

    fn check(e: *Engine) Error!void {
        if (e.m.stop) |s| if (s.ask(s.context)) return error.Stopped;
    }
    fn take(e: *Engine, x: u64, index: u64, out: u64, rows: usize) Error!void {
        const w = e.m.shape.width;
        try e.d.run(.take, rows * w, args(.{ x, index, out }, .{w}, .{}));
    }
    fn start(e: *Engine, line: *const model.Line, learn: ?*const model.Learn) Error!void {
        const n = line.tokens.len;
        std.debug.assert(n <= e.plan.most);
        const w = e.m.shape.width;
        // Then the numbers of the heads lie without gaps, and a head is not
        // too wide for the kernels that see all.
        std.debug.assert(line.beside == 0 or (!e.whole and (e.m.shape.heads * e.m.shape.head) % 16 == 0));
        e.beside = line.beside;
        for (line.segments) |seg| for (seg.start..seg.end) |t| {
            e.numbers[t * 2] = seg.start;
            e.numbers[t * 2 + 1] = seg.end;
        };
        try e.d.put(e.segments, std.mem.sliceAsBytes(e.numbers[0 .. n * 2]));
        if (e.near_segments != 0) {
            const window = e.m.shape.window;
            for (0..n) |t| e.numbers[t * 2] = @intCast(@max(e.numbers[t * 2], (t + 1) -| window));
            try e.d.put(e.near_segments, std.mem.sliceAsBytes(e.numbers[0 .. n * 2]));
        }
        e.by_token = line.axes.len > 0;
        if (e.by_token) {
            const half = e.m.turns.len;
            const turns = e.words[0 .. n * half * 2];
            for (line.axes, 0..) |*places, t| for (e.m.turns, 0..) |by, i| {
                const angle = @as(f64, @floatFromInt(places[i % 3])) * by;
                turns[(t * half + i) * 2] = @floatCast(@cos(angle));
                turns[(t * half + i) * 2 + 1] = @floatCast(@sin(angle));
            };
            try e.d.put(e.own_turns, std.mem.sliceAsBytes(turns));
        }
        if (!e.plan.starts) return e.d.put(e.between[0], std.mem.sliceAsBytes(e.given_rows[0 .. n * w]));
        if (e.m.table != .param) {
            e.m.lookUp(line, e.words, learn);
            return e.d.put(e.between[0], std.mem.sliceAsBytes(e.words[0 .. n * w]));
        }
        if (e.plan.table_rows != null) {
            e.m.lookUpWords(line, e.words, null);
            try e.d.put(e.between[0], std.mem.sliceAsBytes(e.words[0 .. n * w]));
        } else {
            try e.d.put(e.index, std.mem.sliceAsBytes(line.tokens));
            try e.take(e.params[e.m.table.param].w, e.index, e.between[0], n);
            const gain = e.m.shape.word_gain;
            if (gain != 1) try e.d.run(.plus, n * w, args(.{ 0, e.between[0], e.between[0] }, .{1}, .{gain}));
        }
        const k = learn orelse return;
        if (k.noise == 0) return;
        const key = random.mix(k.key, 0);
        try e.d.run(.noise, n * w, args(.{ e.between[0], e.segments }, .{ w, lower(key), upper(key) }, .{k.noise}));
    }
    /// The sum of the losses; with `learn` dx gets the pull on the last
    /// layer's output.
    fn wordLoss(e: *Engine, line: *const model.Line, x: u64, learn: ?*const model.Learn) Error!f64 {
        const s = &e.m.shape;
        const w = s.width;
        const count = try e.pick(line, x);
        if (count == 0) {
            if (e.m.crew) |c| c.count(line, e.words[0..count]);
            if (learn != null) try e.d.zero(e.dx, line.tokens.len * w * 4);
            return 0;
        }
        const list = e.numbers[0..count];
        for (list) |*t| t.* = @intCast(line.targets[t.*]);
        try e.d.put(e.right, std.mem.sliceAsBytes(list));
        const gain = e.gainOf(&e.m.last, e.last);
        try e.forwardNorm(e.picked, gain, w, count, e.picked16, .bf16);
        const own = if (s.tied) &e.m.table else &e.m.out;
        const weight = try e.ready(own, if (s.tied) e.table else e.out, s.vocab, w, 0);
        const losses = e.words[0..count];
        if (learn) |k| if (k.judge) |j| {
            try e.scores(count, weight, null);
            try e.d.get(std.mem.sliceAsBytes(losses), e.losses);
            const both = @as([*]f64, @ptrCast(@alignCast(e.stage.ptr)))[0 .. 2 * count];
            for (both[0..count], losses) |*o, v| o.* = v;
            j.weigh(j.context, line, both[0..count], both[count..]);
            for (losses, both[count..]) |*o, v| o.* = @floatCast(v);
            try e.d.put(e.pulls, std.mem.sliceAsBytes(losses));
        };
        if (learn) |k| if (k.follow) |o| {
            try e.d.put(e.normed, std.mem.sliceAsBytes(o.vectors[0 .. count * w]));
            try e.convert(.f32, e.normed, e.asked16, count, w, false);
        };
        try e.scores(count, weight, learn);
        try e.d.get(std.mem.sliceAsBytes(losses), e.losses);
        var total: f64 = 0;
        for (losses) |v| total += v;
        if (e.m.crew) |c| c.count(line, losses);
        if (learn != null) try e.giveBack(line, count);
        return total;
    }
    /// The last layer's output `x` at the tokens with a target goes to
    /// `picked`; how many there are.
    fn pick(e: *Engine, line: *const model.Line, x: u64) Error!usize {
        var count: usize = 0;
        for (line.targets, 0..) |t, i| if (t >= 0) {
            e.numbers[count] = @intCast(i);
            count += 1;
        };
        if (count == 0) return 0;
        try e.d.put(e.index, std.mem.sliceAsBytes(e.numbers[0..count]));
        try e.take(x, e.index, e.picked, count);
        return count;
    }
    /// dx gets the pull on the last layer's output, from that on the normed
    /// tokens in `d_picked`.
    fn giveBack(e: *Engine, line: *const model.Line, picks: usize) Error!void {
        const n = line.tokens.len;
        const list = e.numbers;
        try e.backNorm(&e.m.last, e.last, e.picked, e.m.shape.width, picks, e.d_picked, e.normed, false);
        var count: usize = 0;
        for (line.targets, list[0..n]) |t, *o| {
            o.* = if (t >= 0) @intCast(count) else kernels.none;
            count += @intFromBool(t >= 0);
        }
        try e.d.put(e.index, std.mem.sliceAsBytes(list[0..n]));
        try e.take(e.normed, e.index, e.dx, n);
    }

    /// As model.sig's.
    pub fn vectors(e: *Engine, line: *const model.Line, learn: ?*const model.Learn, out: []f32) Error!void {
        try e.climb(line, learn, false);
        try e.giveVectors(line, out);
    }
    pub fn trainVectors(e: *Engine, line: *const model.Line, how: *const model.Learn, pulls: []const f32) Error!void {
        try e.climb(line, how, true);
        try e.takePulls(line, pulls);
        try e.descend(line, how, null);
    }
    /// As model.sig's.
    pub fn trainRead(e: *Engine, line: *const model.Line, how: *const model.Learn, by: *const model.Reader(f32)) Error!void {
        try e.climb(line, how, true);
        try e.letRead(line, by);
        try e.descend(line, how, null);
    }

    // The parts of these passes, for a model whose layers are on several
    // cards: all climb, the last makes something of it, all descend.

    /// Through the layers; `keeps`: they will be gone back.
    pub fn climb(e: *Engine, line: *const model.Line, learn: ?*const model.Learn, keeps: bool) Error!void {
        if (keeps) return e.goUp(line, learn.?);
        try e.start(line, learn);
        try e.through(line, learn);
    }
    /// Back through the layers; `pull`: that on the last of these layers, when
    /// another card has it.
    pub fn descend(e: *Engine, line: *const model.Line, how: *const model.Learn, pull_on: ?[]const f32) Error!void {
        if (pull_on) |x| try e.d.put(e.dx, std.mem.sliceAsBytes(x[0 .. line.tokens.len * e.m.shape.width]));
        try e.goDown(line, how);
    }
    /// What the last of these layers gave.
    pub fn giveOutput(e: *Engine, line: *const model.Line, out: []f32) Error!void {
        try e.d.get(std.mem.sliceAsBytes(out[0 .. line.tokens.len * e.m.shape.width]), e.between[e.m.shape.layers]);
    }
    /// The pull on what went into the first of these layers.
    pub fn givePull(e: *Engine, line: *const model.Line, out: []f32) Error!void {
        try e.d.get(std.mem.sliceAsBytes(out[0 .. line.tokens.len * e.m.shape.width]), e.dx);
    }
    /// The sum of the losses of what climbed last.
    pub fn lossOf(e: *Engine, line: *const model.Line, learn: ?*const model.Learn) Error!f64 {
        return e.wordLoss(line, e.between[e.m.shape.layers], learn);
    }
    pub fn giveVectors(e: *Engine, line: *const model.Line, out: []f32) Error!void {
        const w = e.m.shape.width;
        const n = try e.pick(line, e.between[e.m.shape.layers]);
        if (n == 0) return;
        try e.forwardNorm(e.picked, e.gainOf(&e.m.last, e.last), w, n, e.normed, .f32);
        try e.d.get(std.mem.sliceAsBytes(out[0 .. n * w]), e.normed);
    }
    pub fn takePulls(e: *Engine, line: *const model.Line, pulls: []const f32) Error!void {
        const n = try e.pick(line, e.between[e.m.shape.layers]);
        if (n > 0) {
            try e.d.put(e.d_picked, std.mem.sliceAsBytes(pulls[0 .. n * e.m.shape.width]));
            try e.giveBack(line, n);
        } else try e.d.zero(e.dx, line.tokens.len * e.m.shape.width * 4);
    }
    pub fn letRead(e: *Engine, line: *const model.Line, by: *const model.Reader(f32)) Error!void {
        const w = e.m.shape.width;
        const n = try e.pick(line, e.between[e.m.shape.layers]);
        if (n > 0) {
            try e.forwardNorm(e.picked, e.gainOf(&e.m.last, e.last), w, n, e.normed, .f32);
            try e.d.get(std.mem.sliceAsBytes(by.vectors[0 .. n * w]), e.normed);
            by.weigh(by.context, n);
            try e.d.put(e.d_picked, std.mem.sliceAsBytes(by.pulls[0 .. n * w]));
            try e.giveBack(line, n);
        } else try e.d.zero(e.dx, line.tokens.len * w * 4);
    }
    /// As model.sig's `pullIn`, `heard` and `wordsAt`.
    pub fn pullIn(e: *Engine, line: *const model.Line, out: []f32) Error!void {
        try e.d.get(std.mem.sliceAsBytes(out[0..line.vectors.len]), e.dx);
    }
    pub fn heard(e: *Engine, tokens: []const u32, out: []f32) Error!void {
        const w = e.m.shape.width;
        try e.d.put(e.index, std.mem.sliceAsBytes(tokens));
        try e.take(e.between[e.m.shape.layers], e.index, e.picked, tokens.len);
        try e.forwardNorm(e.picked, e.gainOf(&e.m.last, e.last), w, tokens.len, e.normed, .f32);
        try e.d.get(std.mem.sliceAsBytes(out[0 .. tokens.len * w]), e.normed);
    }
    pub fn wordsAt(e: *Engine, t: u32, out: []f32) Error!void {
        const s = &e.m.shape;
        // The last matrix is on the host as well, and one row is soon done.
        const h = e.words[0..s.width];
        try e.heard(&.{t}, h);
        @memset(out[0..s.vocab], 0);
        e.m.product(.{ .rows = 1, .cols = s.vocab, .depth = s.width, .a = h.ptr, .a_stride = s.width, .b = e.m.lastMatrix(), .b_turned = true, .c = out.ptr, .c_stride = s.vocab });
    }
    /// What this one learned in the step does not count.
    pub fn still(e: *Engine, i: usize) Error!void {
        const o = &e.params[i];
        if (!o.elsewhere) try e.d.zero(o.g, o.pulls(e.m.params[i].w.len) * 4);
    }

    fn boundWords(e: *Engine, x: u64, count: usize) Error!void {
        const cap = e.m.shape.score_cap;
        if (cap > 0) try e.d.run(.bound, count, args(.{x}, .{}, .{ 1, cap }));
    }
    /// The losses of the picked words; with `learn` also the pulls on them.
    fn scores(e: *Engine, count: usize, weight: u64, learn: ?*const model.Learn) Error!void {
        const s = &e.m.shape;
        const w = s.width;
        const own = if (s.tied) &e.m.table else &e.m.out;
        const wide = lineOf(s.vocab);
        const thin = lineOf(w);
        const gain: f32 = @floatCast(s.score_gain);
        var first: usize = 0;
        while (first < count) : (first += e.logit_rows) {
            const rows: usize = @min(e.logit_rows, count - first);
            const from = e.picked16 + first * thin * 2;
            try e.multiply(.product, .{ .rows = rows, .cols = s.vocab, .inner = w, .x = from, .x_line = thin, .w = weight, .w_line = thin, .out = e.logits, .out_line = wide, .scale = gain });
            try e.boundWords(e.logits, rows * wide);
            const judged = if (learn) |k| k.judge != null else false;
            const share = if (learn) |k| (if (k.follow) |o| o.share else 0) else 0;
            const follows = share > 0;
            if (follows) {
                try e.multiply(.product, .{ .rows = rows, .cols = s.vocab, .inner = w, .x = e.asked16 + first * thin * 2, .x_line = thin, .w = weight, .w_line = thin, .out = e.asked, .out_line = wide, .scale = gain });
                try e.boundWords(e.asked, rows * wide);
            }
            try e.d.team(.words, rows, s.vocab * 8, args(.{ e.logits, e.right + first * 4, e.losses + first * 4, if (learn == null) 0 else e.pull16, if (judged) e.pulls + first * 4 else 0, if (follows) e.asked else 0 }, .{ s.vocab, wide }, if (learn) |k| [3]f64{ if (judged) 1 else k.scale, k.smoothing, share } else [3]f64{ 0, 0, 0 }));
            if (learn == null) continue;
            if (s.score_cap > 0) try e.d.run(.bound_back, rows * wide, args(.{ e.logits, e.pull16 }, .{}, .{s.score_cap}));
            try e.multiply(.product_back, .{ .rows = rows, .cols = w, .inner = s.vocab, .x = e.pull16, .x_line = wide, .w = weight, .w_line = thin, .out = e.d_picked + first * w * 4, .out_line = w, .scale = gain });
            if (own.* == .param) try e.multiply(.product_grad, .{ .rows = s.vocab, .cols = w, .inner = rows, .x = e.pull16, .x_line = wide, .w = from, .w_line = thin, .out = e.params[own.param].g, .out_line = w, .to = .add, .scale = gain });
        }
    }

    // ── Inputs that wait in RAM ─────────────────────────────────────────

    fn inputSlot(e: *const Engine, l: usize) usize {
        return card.most_slots + l % e.ring;
    }
    fn inputRoom(e: *const Engine, l: usize, n: usize) []u8 {
        return e.ram[e.plan.away * e.layer_bytes + l * e.inputBytes() ..][0 .. n * e.m.shape.width * 4];
    }
    /// Layer `l` of the way there is about to write the input of the next
    /// one, over one that has gone to RAM.
    fn beforeOutput(e: *Engine, l: usize) Error!void {
        if (e.ring == 0) return;
        if (l + 1 >= e.ring) try e.d.begin(e.inputSlot(l + 1));
        e.inputs[(l + 1) % e.ring] = l + 1;
    }
    /// The last few stay where they are.
    fn afterLayer(e: *Engine, l: usize, n: usize) Error!void {
        if (e.ring > 0 and l + e.ring <= e.m.shape.layers) try e.d.leave(e.inputSlot(l), e.between[l], e.inputRoom(l, n));
    }
    /// On the way back it is the turn of layer `l`; the next two come.
    fn beginBack(e: *Engine, l: usize, n: usize) Error!void {
        if (e.ring == 0) return;
        for (0..3) |i| if (l >= i and e.inputs[(l - i) % e.ring] != l - i) {
            try e.d.fetch(e.inputSlot(l - i), e.between[l - i], e.inputRoom(l - i, n));
            e.inputs[(l - i) % e.ring] = l - i;
        };
        try e.d.begin(e.inputSlot(l));
    }
    fn endBack(e: *Engine, l: usize) Error!void {
        if (e.ring > 0) try e.d.end(e.inputSlot(l));
    }

    /// As model.sig's `pass`, `read` and `draw`.
    pub fn pass(e: *Engine, line: *const model.Line) Error!void {
        try e.start(line, null);
        try e.through(line, null);
    }
    pub fn read(e: *Engine, line: *const model.Line, r: *const model.Recall) Error!void {
        e.recall = r;
        defer e.recall = null;
        const n = line.tokens.len;
        try e.start(line, null);
        try e.d.put(e.places_at, std.mem.sliceAsBytes(r.places));
        if (r.runs.len > 0) {
            // Turned as if so many tokens stood before each in its segment.
            for (0..n) |t| {
                e.numbers[t * 2] = @as(u32, @intCast(t)) -% @as(u32, @intCast(r.before(t)));
                e.numbers[t * 2 + 1] = @intCast(t + 1);
            }
            try e.d.put(e.segments, std.mem.sliceAsBytes(e.numbers[0 .. n * 2]));
            try e.d.put(e.runs, std.mem.sliceAsBytes(r.runs));
        }
        try e.through(line, null);
    }
    pub fn draw(e: *Engine, tokens: []const u32, keys: []const u64, sharp: f64, count: usize, out: []u32) Error!void {
        const s = &e.m.shape;
        const w = s.width;
        const n = tokens.len;
        std.debug.assert(n <= e.plan.answers.rows);
        try e.d.put(e.index, std.mem.sliceAsBytes(tokens));
        try e.d.put(e.draw_keys, std.mem.sliceAsBytes(keys));
        try e.take(e.between[s.layers], e.index, e.picked, n);
        try e.forwardNorm(e.picked, e.gainOf(&e.m.last, e.last), w, n, e.picked16, .bf16);
        const weight = try e.ready(if (s.tied) &e.m.table else &e.m.out, if (s.tied) e.table else e.out, s.vocab, w, 0);
        const wide = lineOf(s.vocab);
        const thin = lineOf(w);
        var first: usize = 0;
        while (first < n) : (first += e.logit_rows) {
            const rows: usize = @min(e.logit_rows, n - first);
            try e.multiply(.product, .{ .rows = rows, .cols = s.vocab, .inner = w, .x = e.picked16 + first * thin * 2, .x_line = thin, .w = weight, .w_line = thin, .out = e.logits, .out_line = wide, .scale = @floatCast(s.score_gain) });
            try e.boundWords(e.logits, rows * wide);
            try e.d.team(.choose, rows, s.vocab * 8, args(.{ e.logits, e.draw_keys + first * 8, e.drawn + first * 4 }, .{ count, wide }, .{sharp}));
        }
        try e.d.get(std.mem.sliceAsBytes(out[0..n]), e.drawn);
    }
    fn through(e: *Engine, line: *const model.Line, learn: ?*const model.Learn) Error!void {
        for (0..e.m.shape.layers) |l| {
            try e.check();
            try e.begin(l, .up);
            try e.forwardLayer(l, &e.work[0], line.tokens.len, e.between[l], e.between[l + 1], learn);
            try e.end(l);
        }
    }

    /// As model.sig's.
    pub fn passTaps(e: *Engine, line: *const model.Line, taps: *const model.Taps(f32)) Error!void {
        const s = &e.m.shape;
        const n = line.tokens.len * s.width;
        try e.start(line, null);
        for (0..s.layers) |l| {
            try e.check();
            if (taps.wants(e.plan.before + l)) {
                try e.d.get(std.mem.sliceAsBytes(taps.room[0..n]), e.between[l]);
                taps.keep(e.plan.before + l, taps.room[0..n], s.width);
            }
            try e.begin(l, .up);
            try e.forwardLayer(l, &e.work[0], line.tokens.len, e.between[l], e.between[l + 1], null);
            try e.end(l);
        }
        if (!e.plan.ends) return;
        try e.d.get(std.mem.sliceAsBytes(taps.last[0..n]), e.between[s.layers]);
        taps.keep(e.plan.before + s.layers, taps.last[0..n], s.width);
        e.m.normLast(taps.last[0..n]);
    }

    pub fn loss(e: *Engine, line: *const model.Line) Error!f64 {
        try e.climb(line, null, false);
        return e.lossOf(line, null);
    }
    /// As model.sig's `train`: the loss, and the gradients are added up on
    /// the card.
    pub fn train(e: *Engine, line: *const model.Line, how: *const model.Learn) Error!f64 {
        try e.climb(line, how, true);
        const total = try e.lossOf(line, how);
        try e.descend(line, how, null);
        return total;
    }
    fn goUp(e: *Engine, line: *const model.Line, how: *const model.Learn) Error!void {
        const n = line.tokens.len;
        try e.start(line, how);
        e.inputs = @splat(0);
        for (0..e.m.shape.layers) |l| {
            try e.check();
            try e.begin(l, .up);
            try e.beforeOutput(l);
            try e.forwardLayer(l, e.workOf(l), n, e.between[l], e.between[l + 1], how);
            try e.afterLayer(l, n);
            try e.end(l);
        }
    }
    /// From the pull on the last output, in dx, to all gradients.
    fn goDown(e: *Engine, line: *const model.Line, how: *const model.Learn) Error!void {
        const count = e.m.shape.layers;
        const n = line.tokens.len;
        try e.endBack(count);
        var l = count;
        while (l > 0) {
            l -= 1;
            try e.check();
            try e.begin(l, .down);
            try e.beginBack(l, n);
            // The first room holds the work of the first layer that is kept.
            if (l + e.work.len < count) try e.forwardLayer(l, e.workOf(l), n, e.between[l], e.dh, how);
            try e.backLayer(l, e.workOf(l), n, how);
            try e.endBack(l);
            try e.end(l);
        }
        if (!e.plan.starts) return;
        // The rows of a table that is cut wait for `takeWords`.
        if (e.m.table == .param and (e.plan.table_rows == null or e.table16 != 0)) try e.tableBack(line);
        try e.eyesBack(line, how);
    }
    /// The eyes stay on the host: it gets the pull on what they gave, and
    /// their gradients go to the card's.
    fn eyesBack(e: *Engine, line: *const model.Line, how: *const model.Learn) Error!void {
        const own = e.m.eyes orelse return;
        if (!own.learns or line.pictures.len == 0) return;
        const w = e.m.shape.width;
        const dx = e.words[0 .. line.tokens.len * w];
        for (line.pictures) |*p| try e.d.get(std.mem.sliceAsBytes(dx[p.at * w ..][0 .. p.tokens() * w]), e.dx + p.at * w * 4);
        own.back(e.m, line, dx, how);
        e.eyes_wait = true;
    }
    fn EachOfEyes(comptime what: fn (*Engine, *model.Linear(f32)) Error!void) type {
        return struct {
            fn run(e: *Engine) Error!void {
                const own = e.m.eyes orelse return;
                for (own.blocks) |*b| for (&b.linear) |*x| if (x.a != model.no_param) try what(e, x);
            }
        };
    }
    /// Before the gradients are read or used: those of the eyes, which the
    /// host has added up since the last time, go to the card.
    pub fn gather(e: *Engine) Error!void {
        if (!e.eyes_wait) return;
        e.eyes_wait = false;
        const Give = struct {
            fn one(own: *Engine, x: *model.Linear(f32)) Error!void {
                for ([_]u32{ x.a, x.b, x.length }) |i| if (i != model.no_param) {
                    const g = own.m.params[i].g;
                    try own.d.put(own.params[i].g, std.mem.sliceAsBytes(g));
                };
            }
        };
        try EachOfEyes(Give.one).run(e);
    }
    pub fn square(e: *Engine) Error!f64 {
        try e.gather();
        return Common.square(e);
    }
    pub fn squareOne(e: *Engine, param: usize) Error!f64 {
        try e.gather();
        return Common.squareOne(e, param);
    }
    pub fn squareOf(e: *Engine, which: []const bool) Error!f64 {
        try e.gather();
        return Common.squareOf(e, which);
    }
    pub fn clampGradient(e: *Engine, param: usize, top: f32) Error!void {
        try e.gather();
        return Common.clampGradient(e, param, top);
    }
    pub fn gradient(e: *Engine, param: usize, out: []f32) Error!void {
        try e.gather();
        return Common.gradient(e, param, out);
    }
    pub fn update(e: *Engine, param: usize, how: *const optimizer.How) Error!void {
        try e.gather();
        return Common.update(e, param, how);
    }
    pub fn forget(e: *Engine) Error!void {
        e.eyes_wait = false;
        const Clear = struct {
            fn one(own: *Engine, x: *model.Linear(f32)) Error!void {
                for ([_]u32{ x.a, x.b, x.length }) |i| if (i != model.no_param) @memset(own.m.params[i].g, 0);
            }
        };
        try EachOfEyes(Clear.one).run(e);
        return Common.forget(e);
    }
    /// After a step: the host's eyes learn what the card learned.
    fn bringEyes(e: *Engine) Error!void {
        const own = e.m.eyes orelse return;
        if (!own.learns or !e.plan.starts) return;
        const Take = struct {
            fn one(to: *Engine, x: *model.Linear(f32)) Error!void {
                for ([_]u32{ x.a, x.b, x.length }) |i| if (i != model.no_param) try to.d.get(std.mem.sliceAsBytes(to.m.params[i].w), to.params[i].w);
            }
        };
        try EachOfEyes(Take.one).run(e);
        e.m.renewEyes();
    }
    fn workOf(e: *Engine, l: usize) *const Work {
        return &e.work[(l + e.work.len) -| e.m.shape.layers];
    }
    /// The pull `x` on the words of a line, for the rows of the table that are
    /// here.
    pub fn takeWords(e: *Engine, line: *const model.Line, x: []const f32) Error!void {
        try e.d.put(e.dx, std.mem.sliceAsBytes(x[0 .. line.tokens.len * e.m.shape.width]));
        try e.tableBack(line);
    }
    /// Each word's row gets the pulls of all its places, in their order.
    fn tableBack(e: *Engine, line: *const model.Line) Error!void {
        const own: [2]usize = if (e.plan.table_rows == null or e.table16 != 0) .{ 0, e.m.shape.vocab } else e.plan.table_rows.?;
        var n: usize = 0;
        for (line.tokens, 0..) |token, i| if (token >= own[0] and token - own[0] < own[1]) {
            e.numbers[n] = @intCast(i);
            n += 1;
        };
        const places = e.numbers[0..n];
        const By = struct {
            fn less(tokens: []const u32, a: u32, b: u32) bool {
                return if (tokens[a] == tokens[b]) a < b else tokens[a] < tokens[b];
            }
        };
        std.mem.sortUnstable(u32, places, line.tokens, By.less);
        try e.d.put(e.index, std.mem.sliceAsBytes(places));
        const groups: [][3]u32 = @as([*][3]u32, @ptrCast(e.words.ptr))[0..n];
        var count: usize = 0;
        for (places, 0..) |p, i| {
            const token: u32 = @intCast(line.tokens[p] - own[0]);
            if (count == 0 or groups[count - 1][0] != token) {
                groups[count] = .{ token, @intCast(i), 0 };
                count += 1;
            }
            groups[count - 1][2] = @intCast(i + 1);
        }
        try e.d.put(e.groups, std.mem.sliceAsBytes(groups[0..count]));
        const w = e.m.shape.width;
        const gain = e.m.shape.word_gain;
        if (gain != 1) try e.d.run(.plus, n * w, args(.{ 0, e.dx, e.dx }, .{1}, .{gain}));
        try e.d.run(.give, count * w, args(.{ e.dx, e.index, e.groups, e.params[e.m.table.param].g }, .{w}, .{}));
    }
};
