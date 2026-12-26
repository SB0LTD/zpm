//! model.sig's Model on the card: the same passes over the same weights, and
//! the optimizer. What the products read is 16 bit (bf16), what is added up
//! 32 bit. Frozen weights are bf16 or 4 bits, widened when their turn comes.
//! Everything lies in one block of the card's memory, whose size is known
//! before a weight is read.
//!
//! The host's Model stays the description; its adapters and states are
//! brought up to date by `pull`.
const std = @import("std");
const card = @import("card.sig");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const load = @import("load.sig");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

const Device = card.Device;
const Host = model.Model(f32);
const lineOf = kernels.lineOf;
const args = kernels.args;
const lower = kernels.lower;
const upper = kernels.upper;
pub const Error = card.Error || error{ Stopped, NotEnoughMemory, NotANumber };

/// Why the card cannot take this shape, or null.
pub fn refusal(s: *const model.Shape) ?[]const u8 {
    if (s.head > 128 or s.head % 4 != 0) return "its heads have a size that the card's kernels do not take";
    if (s.width % 8 != 0 or s.inner % 8 != 0) return "its layers have a size that the card's kernels do not take";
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
    states: optimizer.Kind,
    /// The optimizer's memories wait in RAM; each comes for its step.
    states_away: bool = false,
    /// Not 0: it also writes answers, so many at once, of so many tokens with
    /// their prompt, and remembers from `least` to `most` tokens in all.
    answers: struct { rows: usize = 0, longest: usize = 0, least: usize = 0, most: usize = 0 } = .{},
};

/// `w16`: an adapter's matrix as the products read it.
/// `start`: that, or a length, as it began.
/// `state`: the optimizer's memories; `away`: where they are in RAM instead.
const State = struct { w: u64 = 0, w16: u64 = 0, start: u64 = 0, g: u64 = 0, state: u64 = 0, away: usize = 0 };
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
    ranks: [model.module_count]u64 = @splat(0),
};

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
    turns: u64 = 0,
    between: []u64 = &.{},
    /// Where a matrix of a layer lies in its slot, and the size of a slot.
    offsets: [model.module_count]usize = @splat(0),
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
    rooms: []Work = &.{},
    work: []Work = &.{},
    // Rooms that every layer uses.
    segments: u64 = 0,
    wide: u64 = 0,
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
    pull16: u64 = 0,
    losses: u64 = 0,
    right: u64 = 0,
    pulls: u64 = 0,
    groups: u64 = 0,
    sums: u64 = 0,
    /// All gradients, one after the other.
    gradients: u64 = 0,
    gradient_bytes: usize = 0,

    // On the host.
    stage: []u8 = &.{},
    words: []f32 = &.{},
    numbers: []u32 = &.{},

    const nobody = std.math.maxInt(usize);
    /// `now`: how long DoRA's rows are, `now_start`: were at the start.
    const Linear = struct { weight: u64 = 0, bias: u64 = 0, now: u64 = 0, now_start: u64 = 0 };
    const Layer = struct {
        linear: [model.module_count]Linear = @splat(.{}),
        first: u64 = 0,
        second: u64 = 0,
        q: u64 = 0,
        k: u64 = 0,
    };
    const stage_bytes = 16 << 20;
    const square_part = 4096;

    /// Finds a place for everything on a device that only counts, so that
    /// the size is known: `e.d.used` afterwards.
    pub fn init(e: *Engine, memory: *Memory, m: *Host, plan: Plan) Error!void {
        e.* = .{ .d = .{ .kind = .counted, .size = std.math.maxInt(u64) }, .m = m, .plan = plan };
        const s = &m.shape;
        e.layers = try memory.take(Layer, s.layers);
        e.params = try memory.take(State, m.params.len);
        e.between = try memory.take(u64, s.layers + 1);
        e.rooms = try memory.take(Work, s.layers);
        e.work = e.rooms[0..plan.kept];
        e.words = try memory.take(f32, @max(plan.most * s.width, plan.most * s.head));
        var bytes: usize = 0;
        for (m.params) |*p| bytes += std.mem.alignForward(usize, p.w.len * 4, 256);
        e.gradient_bytes = bytes;
        e.numbers = try memory.take(u32, @max(bytes / 4 / square_part * 2 + 2, plan.most * 3));
        e.stage = try memory.take(u8, stage_bytes);
        e.ahead = @min(plan.ahead, card.most_slots - 1);
        try e.place();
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
    fn statesAt(e: *const Engine) usize {
        return e.plan.away * e.layer_bytes + if (e.ring > 0) std.mem.alignForward(usize, e.m.shape.layers * e.inputBytes(), 256) else 0;
    }
    /// After `fill`, with `states_away`: the RAM of a parameter's memories.
    pub fn stateRoom(e: *const Engine, param: usize) []u8 {
        return e.ram[e.statesAt() + e.params[param].away ..][0..optimizer.places(e.kindOf(param), e.m.params[param].w.len).bytes];
    }
    fn kindOf(e: *const Engine, param: usize) optimizer.Kind {
        return e.plan.states.of(e.m.params[param].inner());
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
        try e.place();
    }
    fn matrixBytes(rows: usize, cols: usize) usize {
        return rows * lineOf(cols) * 2;
    }
    fn frozenBytes(w: *const model.Weight(f32), rows: usize, cols: usize) usize {
        return switch (w.*) {
            .plain => matrixBytes(rows, cols),
            .packed_rows => rows * (cols / 32 * 18),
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
    fn place(e: *Engine) Error!void {
        const d = &e.d;
        const m = e.m;
        const s = &m.shape;
        const n = e.plan.most;
        const size = s.heads * s.head;
        const narrow = s.groups * s.head;
        e.lanes = if (s.head <= 64) 64 else 128;
        // The table alone is read on the host when another matrix is last.
        if (s.tied and !e.plan.vectors) e.table = try e.frozen(&m.table, s.vocab, s.width);
        if (!s.tied and !e.plan.vectors) e.out = try e.frozen(&m.out, s.vocab, s.width);
        e.last = try e.vector(m.last.gain);
        // Layers are alike, so that one fits in the place of another.
        e.layer_bytes = 0;
        for (&m.layers[0].linear, &e.offsets) |*x, *o| {
            o.* = e.layer_bytes;
            e.layer_bytes += std.mem.alignForward(usize, frozenBytes(&x.weight, x.out, x.in), 256);
        }
        e.slot_count = @min(e.plan.away, @min(e.plan.ahead + 1, card.most_slots));
        for (e.slots[0..e.slot_count]) |*x| x.* = try d.take(e.layer_bytes);
        var widest: usize = 0;
        var longest: usize = 0;
        var sized: usize = 0;
        var ranks: [model.module_count]bool = @splat(false);
        for (m.layers, e.layers, 0..) |*from, *to, l| {
            for (&from.linear, &to.linear, &ranks) |*x, *o, *r| {
                if (x.a != model.no_param) for ([_]u32{ x.a, x.b }) |i| {
                    const bytes = matrixBytes(m.params[i].rows, m.params[i].cols);
                    e.params[i].w16 = try d.take(bytes);
                    if (e.plan.keep_start) e.params[i].start = try d.take(bytes);
                };
                if (x.length != model.no_param) {
                    o.now = try d.take(x.out * 4);
                    if (e.plan.keep_start) {
                        e.params[x.length].start = try d.take(x.out * 4);
                        o.now_start = try d.take(x.out * 4);
                    }
                    sized = @max(sized, x.out);
                }
                o.weight = if (l < e.plan.away) 0 else try e.frozen(&x.weight, x.out, x.in);
                o.bias = try e.vector(x.bias);
                if (x.weight != .plain) widest = @max(widest, matrixBytes(x.out, x.in));
                longest = @max(longest, x.in);
                r.* = r.* or x.a != model.no_param;
            }
            inline for (.{ "first", "second", "q", "k" }) |name| @field(to, name) = try e.vector(@field(from, name).gain);
        }
        if (!e.plan.vectors and (m.table == .param or !s.tied and m.out == .param)) widest = @max(widest, matrixBytes(s.vocab, s.width));
        e.state_bytes = 0;
        e.state_holds = @splat(nobody);
        var largest: usize = 0;
        var turned: usize = 0;
        var shorter: usize = 0;
        for (m.params, e.params, 0..) |*p, *o, i| {
            o.w = try d.take(p.w.len * 4);
            const kind = e.kindOf(i);
            if (kind.turns()) {
                turned = @max(turned, matrixBytes(p.rows, p.cols));
                shorter = @max(shorter, @min(p.rows, p.cols));
            }
            const bytes = optimizer.places(kind, p.w.len).bytes;
            if (e.plan.states_away) {
                o.away = e.state_bytes;
                e.state_bytes += bytes;
                largest = @max(largest, bytes);
            } else o.state = try d.take(bytes);
        }
        if (e.plan.states_away) for (&e.state_slots) |*x| {
            x.* = try d.take(largest);
        };
        if (turned > 0) {
            for (&e.turning) |*x| x.* = try d.take(turned);
            for (&e.small) |*x| x.* = try d.take(shorter * lineOf(shorter) * 4);
            e.length_at = try d.take(4);
        }
        e.gradients = d.base + d.used;
        for (m.params, e.params) |*p, *o| o.g = try d.take(p.w.len * 4);
        e.turns = try d.take(n * s.head * 4);
        e.segments = try d.take(n * 8);
        e.ring = if (e.plan.inputs_away) card.input_slots else 0;
        for (e.between, 0..) |*b, i| b.* = if (e.ring > 0 and i >= e.ring) e.between[i - e.ring] else try d.take(e.inputBytes());
        var spare: u64 = 0;
        for (e.work, 0..) |*w, i| {
            if (i == 1) spare = d.base + d.used;
            w.* = .{
                .h = try d.take(matrixBytes(n, s.width)),
                .q = try d.take(s.heads * n * e.lanes * 2),
                .k = try d.take(s.groups * n * e.lanes * 2),
                .v = try d.take(s.groups * n * e.lanes * 2),
                .log = try d.take(s.heads * n * 4),
                .seen = try d.take(matrixBytes(n, size)),
                .mid = try d.take(n * s.width * 4),
                .h2 = try d.take(matrixBytes(n, s.width)),
                .g = try d.take(matrixBytes(n, s.inner)),
                .u = try d.take(matrixBytes(n, s.inner)),
            };
            if (s.qk_norm) {
                w.q0 = try d.take(n * size * 4);
                w.k0 = try d.take(n * narrow * 4);
            }
            for (&w.ranks, ranks) |*r, is| if (is) {
                r.* = try d.take(matrixBytes(n, m.rank));
            };
        }
        if (e.work.len == 1) spare = d.base + d.used;
        try e.placeAnswers(spare);
        e.wide = try d.take(widest);
        e.seen32 = try d.take(n * size * 4);
        e.z = try d.take(matrixBytes(n, s.inner));
        for (&e.y) |*y| y.* = try d.take(n * size * 4);
        e.dx = try d.take(n * s.width * 4);
        e.dh = try d.take(n * s.width * 4);
        for (&e.d16) |*x| x.* = try d.take(matrixBytes(n, @max(size, s.inner, s.width)));
        e.dz = try d.take(n * s.inner * 4);
        e.dseen = try d.take(n * size * 4);
        e.dq = try d.take(n * size * 4);
        e.dk = try d.take(n * narrow * 4);
        e.dv = try d.take(n * narrow * 4);
        e.d_heads = try d.take(s.heads * n * e.lanes * 2);
        e.about = try d.take(s.heads * n * 8);
        e.rms = try d.take(n * s.heads * 4);
        e.along = try d.take(n * s.heads * 4);
        e.ranks16 = try d.take(matrixBytes(n, m.rank));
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
        if (!e.plan.vectors) {
            e.logits = try d.take(e.logit_rows * lineOf(s.vocab) * 4);
            e.pull16 = try d.take(matrixBytes(e.logit_rows, s.vocab));
        }
        e.losses = try d.take(n * 4);
        e.right = try d.take(n * 4);
        e.pulls = try d.take(n * 4);
        e.groups = try d.take(n * 12);
        e.sums = try d.take(e.numbers.len * 4);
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
        try e.place();
        const m = e.m;
        const s = &m.shape;
        if (s.tied and !e.plan.vectors) try e.send(&m.table, null, .{ .card = e.table }, s.vocab, s.width);
        if (!s.tied and !e.plan.vectors) try e.send(&m.out, null, .{ .card = e.out }, s.vocab, s.width);
        try e.d.put(e.last, std.mem.sliceAsBytes(m.last.gain));
        for (m.layers, e.layers, 0..) |*from, *to, l| {
            for (&from.linear, &to.linear, e.offsets) |*x, *o, offset| {
                try e.check();
                try e.send(&x.weight, x.source, if (l < e.plan.away) .{ .ram = ram[l * e.layer_bytes + offset ..] } else .{ .card = o.weight }, x.out, x.in);
                try e.d.put(o.bias, std.mem.sliceAsBytes(x.bias));
            }
            inline for (.{ "first", "second", "q", "k" }) |name| try e.d.put(@field(to, name), std.mem.sliceAsBytes(@field(from, name).gain));
        }
        const half = s.head / 2;
        const turns = e.words;
        for (0..e.plan.most) |p| for (m.turns, 0..) |t, i| {
            const angle = @as(f64, @floatFromInt(p)) * t;
            turns[(p * half + i) * 2] = @floatCast(@cos(angle));
            turns[(p * half + i) * 2 + 1] = @floatCast(@sin(angle));
        };
        try e.d.put(e.turns, std.mem.sliceAsBytes(turns[0 .. e.plan.most * s.head]));
        try e.forget();
    }
    const To = union(enum) { card: u64, ram: []u8 };
    fn store(e: *Engine, to: To, at: usize, bytes: []const u8) Error!void {
        switch (to) {
            .card => |start_at| try e.d.put(start_at + at, bytes),
            .ram => |room| @memcpy(room[at..][0..bytes.len], bytes),
        }
    }
    /// A frozen matrix, some rows at a time.
    fn send(e: *Engine, w: *const model.Weight(f32), source: ?matrix.Rows(f32), to: To, rows: usize, cols: usize) Error!void {
        const plain = switch (w.*) {
            .param => return,
            .plain => |r| r,
            .packed_rows => |p| return if (p.bytes.len > 0) e.store(to, 0, p.bytes) else e.pack(source.?, to, rows, cols),
        };
        const line = lineOf(cols);
        const some = e.stage.len / (line * 2);
        const room: [*]u16 = @ptrCast(@alignCast(e.stage.ptr));
        var row: usize = 0;
        while (row < rows) : (row += some) {
            const now = @min(some, rows - row);
            e.m.pool.each(now, &Brain{ .from = plain, .first = row, .cols = cols, .line = line, .to = room });
            try e.store(to, row * line * 2, e.stage[0 .. now * line * 2]);
        }
    }
    const Brain = struct {
        from: matrix.Rows(f32),
        first: usize,
        cols: usize,
        line: usize,
        to: [*]u16,
        pub fn run(b: *const Brain, i: usize) void {
            const out = b.to[i * b.line ..][0..b.line];
            var at: usize = 0;
            while (at < b.cols) : (at += 256) {
                var x: [256]f32 = undefined;
                const n = @min(256, b.cols - at);
                for (out[at..][0..n], b.from.part(b.first + i, at, x[0..n])) |*o, v| o.* = kernels.toBrain(v);
            }
            @memset(out[b.cols..], 0);
        }
    };
    fn pack(e: *Engine, from: matrix.Rows(f32), to: To, rows: usize, cols: usize) Error!void {
        const size = cols / 32 * 18;
        const some = e.stage.len / size;
        var row: usize = 0;
        while (row < rows) : (row += some) {
            const now = @min(some, rows - row);
            var part = from;
            part.above += row;
            if (!load.pack(e.m.pool, part, now, cols, e.stage)) return error.NotANumber;
            try e.store(to, row * size, e.stage[0 .. now * size]);
        }
    }
    /// What learns: the weights and the optimizer's memories, to the card.
    /// Memories that wait in RAM may be there already.
    pub fn push(e: *Engine, states: []const optimizer.State) Error!void {
        if (e.plan.states_away) try e.d.wait();
        for (e.m.params, e.params, states, 0..) |*p, *o, *s, i| {
            try e.d.put(o.w, std.mem.sliceAsBytes(p.w));
            try e.fresh(i);
            if (!e.plan.states_away) {
                try e.d.put(o.state, s.room);
                continue;
            }
            const to = e.stateRoom(i);
            if (to.ptr != s.room.ptr) @memcpy(to, s.room);
        }
    }
    pub fn pullWeights(e: *Engine) Error!void {
        for (e.m.params, e.params) |*p, *o| try e.d.get(std.mem.sliceAsBytes(p.w), o.w);
    }
    pub fn pull(e: *Engine, states: []const optimizer.State) Error!void {
        try e.pullWeights();
        if (e.plan.states_away) try e.d.wait();
        for (e.params, states, 0..) |*o, *s, i| {
            if (!e.plan.states_away) {
                try e.d.get(s.room, o.state);
                continue;
            }
            const from = e.stateRoom(i);
            if (from.ptr != s.room.ptr) @memcpy(s.room, from);
        }
    }
    /// The gradient of a parameter, for the tests.
    pub fn gradient(e: *Engine, param: usize, out: []f32) Error!void {
        try e.d.get(std.mem.sliceAsBytes(out), e.params[param].g);
    }

    // ── The optimizer ───────────────────────────────────────────────────

    pub fn forget(e: *Engine) Error!void {
        try e.d.zero(e.gradients, e.gradient_bytes);
    }
    /// The sum of the squares of all gradients.
    pub fn square(e: *Engine) Error!f64 {
        const count = e.gradient_bytes / 4;
        const parts = (count + square_part - 1) / square_part;
        try e.d.run(.squares, parts, args(.{ e.gradients, e.sums }, .{count}, .{}));
        const sums = @as([*]f64, @ptrCast(@alignCast(e.numbers.ptr)))[0..parts];
        try e.d.get(std.mem.sliceAsBytes(sums), e.sums);
        var total: f64 = 0;
        for (sums) |x| total += x;
        return total;
    }
    /// Memories from RAM come sooner when the next one is the next parameter.
    pub fn update(e: *Engine, param: usize, how: *const optimizer.How) Error!void {
        const o = &e.params[param];
        const len = e.m.params[param].w.len;
        const slot = param % card.state_slots;
        var at = o.state;
        if (e.plan.states_away) {
            at = e.state_slots[slot];
            try e.bringState(param);
            if (param + 1 < e.params.len) try e.bringState(param + 1);
            try e.d.begin(state_slot + slot);
        }
        const kind = e.kindOf(param);
        const p = optimizer.places(kind, len);
        const c = how.numbers(kind);
        const key = how.keyFor(param);
        const a = args(.{ o.w, o.g, at + p.m, at + p.v, at + p.m_scale, at + p.v_scale }, .{ len, lower(key), upper(key) }, .{ c.b1, c.b2, c.n1, c.n2, c.size, c.root, c.keep, c.eps, c.scale });
        switch (kind) {
            .full => try e.d.run(.adam, len, a),
            .eight => try e.d.team(.adam8, (len + 255) / 256, 1 << 12, a),
            .lion => try e.d.team(.lion8, (len + 255) / 256, 1 << 12, a),
            .muon => try e.d.run(.moment, len, a),
            .muon8 => try e.d.team(.moment8, (len + 255) / 256, 1 << 12, a),
        }
        if (e.plan.states_away) {
            try e.d.leave(state_slot + slot, at, e.stateRoom(param));
            e.state_holds[slot] = nobody;
        }
        if (kind.turns()) try e.turnMatrix(param, c.keep, how.reach(e.m.params[param].rows, e.m.params[param].cols));
        try e.fresh(param);
    }
    /// Muon: what the gradient's place holds now is made orthogonal, and the
    /// weights go against it.
    fn turnMatrix(e: *Engine, param: usize, keep: f32, reach: f32) Error!void {
        const p = &e.m.params[param];
        const o = &e.params[param];
        const rows = p.rows;
        const cols = p.cols;
        const parts = (p.w.len + square_part - 1) / square_part;
        try e.d.run(.squares, parts, args(.{ o.g, e.sums }, .{p.w.len}, .{}));
        try e.d.run(.inverse, 1, args(.{ e.sums, e.length_at }, .{parts}, .{}));
        const line = lineOf(cols);
        try e.d.run(.times, rows * line, args(.{ o.g, e.length_at, e.turning[0] }, .{ cols, line }, .{}));
        const k = @min(rows, cols);
        const thin = lineOf(k);
        const gram, const twice, const poly = e.small;
        for (0..optimizer.muon_steps) |i| {
            const x = e.turning[i % 2];
            const y = e.turning[1 - i % 2];
            try e.multiply(if (rows <= cols) .product else .product_grad, .{ .rows = k, .cols = k, .inner = @max(rows, cols), .x = x, .x_line = line, .w = x, .w_line = line, .out = gram, .out_line = thin, .to = .brain });
            try e.multiply(.product, .{ .rows = k, .cols = k, .inner = k, .x = gram, .x_line = thin, .w = gram, .w_line = thin, .out = twice, .out_line = k });
            try e.d.run(.polynomial, k * thin, args(.{ gram, twice, poly }, .{ k, thin }, optimizer.muon_turn));
            if (rows <= cols) {
                try e.multiply(.product_back, .{ .rows = rows, .cols = cols, .inner = k, .x = poly, .x_line = thin, .w = x, .w_line = line, .out = y, .out_line = line, .to = .brain });
            } else try e.multiply(.product, .{ .rows = rows, .cols = cols, .inner = k, .x = x, .x_line = line, .w = poly, .w_line = thin, .out = y, .out_line = line, .to = .brain });
        }
        try e.d.run(.against, p.w.len, args(.{ o.w, e.turning[optimizer.muon_steps % 2] }, .{ cols, line }, .{ keep, reach }));
    }
    const state_slot = card.most_slots + card.input_slots;
    fn bringState(e: *Engine, param: usize) Error!void {
        const slot = param % card.state_slots;
        if (e.state_holds[slot] == param) return;
        try e.d.fetch(state_slot + slot, e.state_slots[slot], e.stateRoom(param));
        e.state_holds[slot] = param;
    }
    /// After the weights have changed: DoRA's lengths.
    pub fn renew(e: *Engine) Error!void {
        for (e.m.layers, e.layers, 0..) |*from, *own, l| {
            var any = false;
            for (&from.linear) |*x| any = any or x.length != model.no_param;
            if (!any) continue;
            try e.begin(l, .up);
            for (&from.linear, &own.linear, 0..) |*x, *o, i| if (x.length != model.no_param) {
                const w = try e.ready(&x.weight, e.weightOf(l, @fromBackingInt(@intCast(i))), x.out, x.in);
                try e.d.run(.lengths, x.out, args(.{ w, e.params[x.a].w16, e.params[x.b].w16, o.now }, .{ x.in, e.m.rank, lineOf(x.in), lineOf(e.m.rank) }, .{e.m.scale}));
            };
            try e.end(l);
        }
    }
    /// The adapter as it is now is the start.
    pub fn keepStart(e: *Engine) Error!void {
        for (e.m.layers, e.layers) |*from, *own| for (&from.linear, &own.linear) |*x, *o| {
            if (x.a == model.no_param) continue;
            for ([_]u32{ x.a, x.b }) |i| try e.convert(.f32, e.params[i].w, e.params[i].start, e.m.params[i].rows, e.m.params[i].cols, false);
            if (x.length == model.no_param) continue;
            // out = x + nothing: a copy.
            try e.d.zero(e.dx, x.out * 4);
            try e.plus(e.params[x.length].w, e.dx, e.params[x.length].start, x.out);
            try e.plus(o.now, e.dx, o.now_start, x.out);
        };
    }
    /// An adapter's matrix has changed.
    fn fresh(e: *Engine, param: usize) Error!void {
        const p = &e.m.params[param];
        const o = &e.params[param];
        if (o.w16 != 0) try e.convert(.f32, o.w, o.w16, p.rows, p.cols, false);
    }

    // ── Layers that wait in RAM ─────────────────────────────────────────

    fn slotOf(e: *const Engine, l: usize) usize {
        return l % e.slot_count;
    }
    fn fetch(e: *Engine, l: usize) Error!void {
        const slot = e.slotOf(l);
        if (e.holds[slot] == l) return;
        try e.d.fetch(slot, e.slots[slot], e.ram[l * e.layer_bytes ..][0..e.layer_bytes]);
        e.holds[slot] = l;
    }
    /// It is the turn of layer `l`; the next ones are on their way.
    fn begin(e: *Engine, l: usize, way: enum { down, up }) Error!void {
        if (l < e.plan.away) {
            try e.fetch(l);
            try e.d.begin(e.slotOf(l));
        }
        for (1..@min(e.ahead, e.slot_count -| 1) + 1) |i| {
            if (way == .down and i > l) break;
            const next = if (way == .up) l + i else l - i;
            if (next < e.plan.away) try e.fetch(next);
        }
    }
    fn end(e: *Engine, l: usize) Error!void {
        if (l < e.plan.away) try e.d.end(e.slotOf(l));
    }
    fn weightOf(e: *const Engine, l: usize, module: model.Module) u64 {
        const i = @backingInt(module);
        return if (l < e.plan.away) e.slots[e.slotOf(l)] + e.offsets[i] else e.layers[l].linear[i].weight;
    }

    // ── Parts of a layer ────────────────────────────────────────────────

    const Multiply = struct { rows: usize, cols: usize, inner: usize, x: u64, x_line: usize, w: u64, w_line: usize, out: u64, out_line: usize, scale: f32 = 1, to: enum { put, add, brain } = .put, bias: u64 = 0, x2: u64 = 0, w2: u64 = 0, w2_line: usize = 0, inner2: usize = 0 };
    fn multiply(e: *Engine, which: card.Team, p: Multiply) Error!void {
        if (p.rows == 0 or p.inner == 0) return;
        try e.d.team(which, teams.productBlocks(p.cols, p.rows), 128 * 128 * (p.inner + p.inner2), args(.{ p.x, p.w, p.out, p.x2, p.w2, p.bias }, .{ p.inner, p.cols, p.rows, p.x_line, p.w_line, p.out_line, 8, @backingInt(p.to), p.inner2, p.w2_line }, .{p.scale}));
    }
    fn convert(e: *Engine, kind: kernels.Type, from: u64, to: u64, rows: usize, cols: usize, spread: bool) Error!void {
        const line = lineOf(cols);
        // Whole rows that a kernel's counter holds.
        const some = (1 << 31) / line;
        var row: usize = 0;
        while (row < rows) : (row += some) {
            const now = @min(some, rows - row);
            const size = cols * 4;
            try e.d.run(.convert, now * line, args(.{ from + row * size, to + row * line * 2 }, .{ @backingInt(kind), cols, cols, line, @intFromBool(spread) }, .{}));
        }
    }
    /// The matrix as the products read it.
    fn ready(e: *Engine, w: *const model.Weight(f32), stored: u64, rows: usize, cols: usize) Error!u64 {
        switch (w.*) {
            .plain => return stored,
            .packed_rows => try e.d.run(.widen, rows * cols / 8, args(.{ stored, e.wide }, .{}, .{})),
            .param => |p| try e.convert(.f32, e.params[p].w, e.wide, rows, cols, true),
        }
        return e.wide;
    }
    fn gainOf(e: *const Engine, x: *const model.Norm(f32), stored: u64) u64 {
        return if (x.param == model.no_param) stored else e.params[x.param].w;
    }
    /// Below this a random number means: left out.
    fn limitOf(share: f64) u64 {
        return @intFromFloat(share * 0x1p64);
    }
    /// x as the adapter sees it.
    fn droppedOf(e: *Engine, l: usize, module: model.Module, in: usize, x: u64, n: usize, learn: ?*const model.Learn) Error!u64 {
        const p = if (learn) |k| k.dropout else 0;
        if (p == 0) return x;
        const key = Host.dropKey(learn.?.key, l, module);
        const line = lineOf(in);
        try e.d.run(.drop, n * line, args(.{ x, e.dropped }, .{ in, line, line, @backingInt(kernels.Type.bf16), 0, lower(key), upper(key), lower(limitOf(p)), upper(limitOf(p)) }, .{1 / (1 - p)}));
        return e.dropped;
    }
    fn halfOf(e: *const Engine, param: u32) u64 {
        return if (e.with == .start) e.params[param].start else e.params[param].w16;
    }
    /// y = x through the layer; x is bf16, y f32 without gaps or bf16.
    fn forwardLinear(e: *Engine, l: usize, module: model.Module, x: u64, y: u64, to: kernels.Type, ranks: u64, n: usize, learn: ?*const model.Learn) Error!void {
        const at = &e.m.layers[l].linear[@backingInt(module)];
        const own = &e.layers[l].linear[@backingInt(module)];
        const line = lineOf(at.in);
        const r = e.m.rank;
        const thin = lineOf(r);
        const adapter = at.a != model.no_param and e.with != .none;
        if (adapter) {
            const from = try e.droppedOf(l, module, at.in, x, n, learn);
            try e.multiply(.product, .{ .rows = n, .cols = r, .inner = at.in, .x = from, .x_line = line, .w = e.halfOf(at.a), .w_line = line, .out = ranks, .out_line = thin, .scale = e.m.scale, .to = .brain });
        }
        const w = try e.ready(&at.weight, e.weightOf(l, module), at.out, at.in);
        const bias = if (at.bias_param == model.no_param) own.bias else e.params[at.bias_param].w;
        const wide = if (to == .f32) at.out else lineOf(at.out);
        const sized = at.length != model.no_param and adapter;
        try e.multiply(.product, .{ .rows = n, .cols = at.out, .inner = at.in, .x = x, .x_line = line, .w = w, .w_line = line, .out = y, .out_line = wide, .to = if (to == .f32) .put else .brain, .bias = if (sized) 0 else bias, .x2 = ranks, .w2 = if (adapter) e.halfOf(at.b) else 0, .w2_line = thin, .inner2 = if (adapter) r else 0 });
        if (!sized) return;
        const own_length = e.with == .own;
        try e.d.run(.sized, n * wide, args(.{ y, if (own_length) e.params[at.length].w else e.params[at.length].start, if (own_length) own.now else own.now_start, bias, y }, .{ at.out, wide, @backingInt(to) }, .{}));
    }
    /// dx = (dx +) the pull through the layer; its own gradients as well.
    /// x and dy are bf16, dx f32.
    fn backLinear(e: *Engine, l: usize, module: model.Module, x: u64, pull_16: u64, dx: u64, add: bool, ranks: u64, n: usize, learn: *const model.Learn) Error!void {
        const at = &e.m.layers[l].linear[@backingInt(module)];
        const in = lineOf(at.in);
        const out = lineOf(at.out);
        const r = e.m.rank;
        const thin = lineOf(r);
        const adapter = at.a != model.no_param;
        const keep = learn.dropout == 0;
        const w = try e.ready(&at.weight, e.weightOf(l, module), at.out, at.in);
        var dy = pull_16;
        if (at.length != model.no_param) {
            const now = e.layers[l].linear[@backingInt(module)].now;
            const o = &e.params[at.length];
            try e.multiply(.product, .{ .rows = n, .cols = at.out, .inner = at.in, .x = x, .x_line = in, .w = w, .w_line = in, .out = e.sized[0], .out_line = out, .to = .brain, .x2 = ranks, .w2 = e.params[at.b].w16, .w2_line = thin, .inner2 = r });
            try e.d.run(.column_products, at.out, args(.{ e.sized[0], dy, now, o.g }, .{ out, n }, .{}));
            try e.d.run(.sized, n * out, args(.{ dy, o.w, now, 0, e.sized[1] }, .{ at.out, out, @backingInt(kernels.Type.bf16) }, .{}));
            dy = e.sized[1];
        }
        if (adapter) {
            const a = &e.params[at.a];
            const b = &e.params[at.b];
            // The forward pass put the adapter's scale into `ranks`.
            try e.multiply(.product_grad, .{ .rows = at.out, .cols = r, .inner = n, .x = dy, .x_line = out, .w = ranks, .w_line = thin, .out = b.g, .out_line = r, .to = .add });
            try e.multiply(.product_back, .{ .rows = n, .cols = r, .inner = at.out, .x = dy, .x_line = out, .w = b.w16, .w_line = thin, .out = e.ranks16, .out_line = thin, .scale = e.m.scale, .to = .brain });
            const from = try e.droppedOf(l, module, at.in, x, n, learn);
            try e.multiply(.product_grad, .{ .rows = r, .cols = at.in, .inner = n, .x = e.ranks16, .x_line = thin, .w = from, .w_line = in, .out = a.g, .out_line = at.in, .to = .add });
        }
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = at.out, .x = dy, .x_line = out, .w = w, .w_line = in, .out = dx, .out_line = at.in, .to = if (add) .add else .put, .x2 = e.ranks16, .w2 = if (adapter) e.params[at.a].w16 else 0, .w2_line = in, .inner2 = if (adapter and keep) r else 0 });
        if (at.weight == .param) try e.multiply(.product_grad, .{ .rows = at.out, .cols = at.in, .inner = n, .x = dy, .x_line = out, .w = x, .w_line = in, .out = e.params[at.weight.param].g, .out_line = at.in, .to = .add });
        if (at.bias_param != model.no_param) try e.d.run(.column_sums, at.out, args(.{ pull_16, e.params[at.bias_param].g }, .{ out, n }, .{}));
        if (!adapter or keep) return;
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = r, .x = e.ranks16, .x_line = thin, .w = e.params[at.a].w16, .w_line = in, .out = e.dropped_back, .out_line = at.in });
        const p = learn.dropout;
        const key = Host.dropKey(learn.key, l, module);
        try e.d.run(.drop, n * at.in, args(.{ e.dropped_back, dx }, .{ at.in, at.in, at.in, @backingInt(kernels.Type.f32), 1, lower(key), upper(key), lower(limitOf(p)), upper(limitOf(p)) }, .{1 / (1 - p)}));
    }
    /// Rows of `width`; y as f32 without gaps, or as the products read it.
    fn forwardNorm(e: *Engine, x: u64, gain: u64, width: usize, rows: usize, y: u64, kind: kernels.Type) Error!void {
        try e.d.run(.rms, rows, args(.{ x, e.rms }, .{width}, .{e.m.shape.eps}));
        const line = if (kind == .f32) width else lineOf(width);
        try e.d.run(.scaled, rows * line, args(.{ x, e.rms, gain, y }, .{ width, @backingInt(kind), line }, .{}));
    }
    /// dx = (dx +) the pull through the norm; the gain's own as well.
    fn backNorm(e: *Engine, at: *const model.Norm(f32), stored: u64, x: u64, width: usize, rows: usize, dy: u64, dx: u64, add: bool) Error!void {
        const gain = e.gainOf(at, stored);
        try e.d.run(.rms, rows, args(.{ x, e.rms }, .{width}, .{e.m.shape.eps}));
        try e.d.run(.along, rows, args(.{ x, e.rms, gain, dy, e.along }, .{width}, .{}));
        try e.d.run(.norm_back, rows * width, args(.{ x, e.rms, gain, dy, e.along, dx }, .{ width, @intFromBool(add) }, .{}));
        if (at.param != model.no_param) try e.d.run(.gain_sum, width, args(.{ x, e.rms, dy, e.params[at.param].g }, .{ width, rows }, .{}));
    }
    fn sort(e: *Engine, x: u64, out: u64, heads: usize, n: usize, turn: bool) Error!void {
        try e.d.run(.sort, heads * n * e.lanes, args(.{ x, if (turn) e.turns else 0, e.segments, out }, .{ e.m.shape.head, heads, n, e.lanes }, .{}));
    }
    fn turnBack(e: *Engine, x: u64, out: u64, heads: usize, n: usize, kind: kernels.Type) Error!void {
        const size = heads * e.m.shape.head;
        const line = if (kind == .f32) size else lineOf(size);
        try e.d.run(.turn_back, n * line, args(.{ x, e.turns, e.segments, out }, .{ e.m.shape.head, heads, @backingInt(kind), line }, .{}));
    }
    fn attend(e: *Engine, which: enum { forward, queries, keys }, n: usize, p: [8]u64) Error!void {
        const s = &e.m.shape;
        var a = args(.{}, .{ n, s.heads, s.heads / s.groups, s.head }, .{1 / @sqrt(@as(f64, @floatFromInt(s.head)))});
        a.p = p;
        const big = e.lanes == 128;
        const heads = if (which == .keys) s.groups else s.heads;
        try e.d.team(switch (which) {
            .forward => if (big) .attend_128 else .attend_64,
            .queries => if (big) .queries_back_128 else .queries_back_64,
            .keys => if (big) .keys_back_128 else .keys_back_64,
        }, teams.attentionBlocks(heads, n), 64 * n * e.lanes * @as(usize, switch (which) {
            .forward => 2,
            .queries => 3,
            .keys => 4 * s.heads / s.groups,
        }), a);
    }
    fn plus(e: *Engine, x: u64, y: u64, out: u64, count: usize) Error!void {
        try e.d.run(.plus, count, args(.{ x, y, out }, .{}, .{}));
    }

    fn gate(e: *Engine, w: *const Work, n: usize) Error!void {
        try e.d.run(.gate, n * lineOf(e.m.shape.inner), args(.{ w.g, w.u, e.z }, .{}, .{}));
    }

    fn forwardLayer(e: *Engine, l: usize, w: *const Work, n: usize, x: u64, y: u64, learn: ?*const model.Learn) Error!void {
        const s = &e.m.shape;
        const at = &e.m.layers[l];
        const own = &e.layers[l];
        const size = s.heads * s.head;
        try e.forwardNorm(x, e.gainOf(&at.first, own.first), s.width, n, w.h, .bf16);
        const q = if (s.qk_norm) w.q0 else e.y[0];
        const k = if (s.qk_norm) w.k0 else e.y[0];
        try e.forwardLinear(l, .q_proj, w.h, q, .f32, w.ranks[0], n, learn);
        if (s.qk_norm) try e.forwardNorm(q, e.gainOf(&at.q, own.q), s.head, n * s.heads, e.y[0], .f32);
        try e.sort(e.y[0], w.q, s.heads, n, true);
        try e.forwardLinear(l, .k_proj, w.h, k, .f32, w.ranks[1], n, learn);
        if (s.qk_norm) try e.forwardNorm(k, e.gainOf(&at.k, own.k), s.head, n * s.groups, e.y[0], .f32);
        try e.sort(e.y[0], w.k, s.groups, n, true);
        try e.forwardLinear(l, .v_proj, w.h, e.y[0], .f32, w.ranks[2], n, learn);
        try e.sort(e.y[0], w.v, s.groups, n, false);
        const offset = l * e.places * s.groups * e.lanes * 2;
        if (e.recall != null) for ([_]u64{ w.k, w.v }, [_]u64{ e.keys, e.known }) |from, to| {
            try e.d.run(.remember, s.groups * n * e.lanes, args(.{ from, to + offset, e.places_at }, .{ e.lanes, n, e.places }, .{}));
        };
        if (e.recall != null and e.recall.?.runs.len > 0) {
            const longest = e.plan.answers.longest;
            try e.d.team(.recall, s.heads * n, longest * s.head * 2, args(.{ w.q, e.keys + offset, e.known + offset, e.seen32, e.runs, e.recall_room }, .{ n, s.heads, s.heads / s.groups, s.head, e.lanes, e.places, longest }, .{1 / @sqrt(@as(f64, @floatFromInt(s.head)))}));
        } else try e.attend(.forward, n, .{ w.q, w.k, w.v, e.seen32, w.log, e.segments, 0, 0 });
        try e.convert(.f32, e.seen32, w.seen, n, size, false);
        try e.forwardLinear(l, .o_proj, w.seen, y, .f32, w.ranks[3], n, learn);
        try e.plus(x, y, w.mid, n * s.width);
        try e.forwardNorm(w.mid, e.gainOf(&at.second, own.second), s.width, n, w.h2, .bf16);
        try e.forwardLinear(l, .gate_proj, w.h2, w.g, .bf16, w.ranks[4], n, learn);
        try e.forwardLinear(l, .up_proj, w.h2, w.u, .bf16, w.ranks[5], n, learn);
        try e.gate(w, n);
        try e.forwardLinear(l, .down_proj, e.z, y, .f32, w.ranks[6], n, learn);
        try e.plus(w.mid, y, y, n * s.width);
    }
    /// dx holds the pull on the output and then that on the input.
    fn backLayer(e: *Engine, l: usize, w: *const Work, n: usize, learn: *const model.Learn) Error!void {
        const s = &e.m.shape;
        const at = &e.m.layers[l];
        const own = &e.layers[l];
        const size = s.heads * s.head;
        const narrow = s.groups * s.head;
        try e.convert(.f32, e.dx, e.d16[0], n, s.width, false);
        try e.gate(w, n);
        try e.backLinear(l, .down_proj, e.z, e.d16[0], e.dz, false, w.ranks[6], n, learn);
        const line = lineOf(s.inner);
        try e.d.run(.gate_back, n * line, args(.{ w.g, w.u, e.dz, e.d16[0], e.d16[1] }, .{ s.inner, line }, .{}));
        try e.backLinear(l, .gate_proj, w.h2, e.d16[0], e.dh, false, w.ranks[4], n, learn);
        try e.backLinear(l, .up_proj, w.h2, e.d16[1], e.dh, true, w.ranks[5], n, learn);
        try e.backNorm(&at.second, own.second, w.mid, s.width, n, e.dh, e.dx, true);
        // The attention half.
        try e.convert(.f32, e.dx, e.d16[0], n, s.width, false);
        try e.backLinear(l, .o_proj, w.seen, e.d16[0], e.dseen, false, w.ranks[3], n, learn);
        try e.d.run(.means, s.heads * n, args(.{ e.dseen, w.seen, w.log, e.about }, .{ s.head, s.heads, n, lineOf(size) }, .{}));
        try e.sort(e.dseen, e.d_heads, s.heads, n, false);
        try e.attend(.queries, n, .{ w.q, w.k, w.v, e.d_heads, e.about, e.segments, e.dq, 0 });
        try e.attend(.keys, n, .{ w.q, w.k, w.v, e.d_heads, e.about, e.segments, e.dk, e.dv });
        const d = e.d16[0];
        if (s.qk_norm) {
            try e.turnBack(e.dq, e.y[0], s.heads, n, .f32);
            try e.backNorm(&at.q, own.q, w.q0, s.head, n * s.heads, e.y[0], e.y[1], false);
            try e.convert(.f32, e.y[1], d, n, size, false);
        } else try e.turnBack(e.dq, d, s.heads, n, .bf16);
        try e.backLinear(l, .q_proj, w.h, d, e.dh, false, w.ranks[0], n, learn);
        if (s.qk_norm) {
            try e.turnBack(e.dk, e.y[0], s.groups, n, .f32);
            try e.backNorm(&at.k, own.k, w.k0, s.head, n * s.groups, e.y[0], e.y[1], false);
            try e.convert(.f32, e.y[1], d, n, narrow, false);
        } else try e.turnBack(e.dk, d, s.groups, n, .bf16);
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
        for (line.segments) |seg| for (seg.start..seg.end) |t| {
            e.numbers[t * 2] = seg.start;
            e.numbers[t * 2 + 1] = seg.end;
        };
        try e.d.put(e.segments, std.mem.sliceAsBytes(e.numbers[0 .. n * 2]));
        if (e.m.table != .param) {
            e.m.lookUp(line, e.words, learn);
            return e.d.put(e.between[0], std.mem.sliceAsBytes(e.words[0 .. n * w]));
        }
        try e.d.put(e.index, std.mem.sliceAsBytes(line.tokens));
        try e.take(e.params[e.m.table.param].w, e.index, e.between[0], n);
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
            if (learn != null) try e.d.zero(e.dx, line.tokens.len * w * 4);
            return 0;
        }
        const list = e.numbers[0..count];
        for (list) |*t| t.* = @intCast(line.targets[t.*]);
        try e.d.put(e.right, std.mem.sliceAsBytes(list));
        const gain = e.gainOf(&e.m.last, e.last);
        try e.forwardNorm(e.picked, gain, w, count, e.picked16, .bf16);
        const own = if (s.tied) &e.m.table else &e.m.out;
        const weight = try e.ready(own, if (s.tied) e.table else e.out, s.vocab, w);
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
        try e.scores(count, weight, learn);
        try e.d.get(std.mem.sliceAsBytes(losses), e.losses);
        var total: f64 = 0;
        for (losses) |v| total += v;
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
        const w = e.m.shape.width;
        try e.start(line, learn);
        try e.through(line, learn);
        const n = try e.pick(line, e.between[e.m.shape.layers]);
        if (n == 0) return;
        try e.forwardNorm(e.picked, e.gainOf(&e.m.last, e.last), w, n, e.normed, .f32);
        try e.d.get(std.mem.sliceAsBytes(out[0 .. n * w]), e.normed);
    }
    pub fn trainVectors(e: *Engine, line: *const model.Line, how: *const model.Learn, pulls: []const f32) Error!void {
        try e.goUp(line, how);
        const n = try e.pick(line, e.between[e.m.shape.layers]);
        if (n > 0) {
            try e.d.put(e.d_picked, std.mem.sliceAsBytes(pulls[0 .. n * e.m.shape.width]));
            try e.giveBack(line, n);
        } else try e.d.zero(e.dx, line.tokens.len * e.m.shape.width * 4);
        try e.goDown(line, how);
    }

    /// The losses of the picked words; with `learn` also the pulls on them.
    fn scores(e: *Engine, count: usize, weight: u64, learn: ?*const model.Learn) Error!void {
        const s = &e.m.shape;
        const w = s.width;
        const own = if (s.tied) &e.m.table else &e.m.out;
        const wide = lineOf(s.vocab);
        const thin = lineOf(w);
        var first: usize = 0;
        while (first < count) : (first += e.logit_rows) {
            const rows = @min(e.logit_rows, count - first);
            const from = e.picked16 + first * thin * 2;
            try e.multiply(.product, .{ .rows = rows, .cols = s.vocab, .inner = w, .x = from, .x_line = thin, .w = weight, .w_line = thin, .out = e.logits, .out_line = wide });
            const judged = if (learn) |k| k.judge != null else false;
            try e.d.team(.words, rows, s.vocab * 8, args(.{ e.logits, e.right + first * 4, e.losses + first * 4, if (learn == null) 0 else e.pull16, if (judged) e.pulls + first * 4 else 0 }, .{ s.vocab, wide }, if (learn) |k| [2]f64{ if (judged) 1 else k.scale, k.smoothing } else [2]f64{ 0, 0 }));
            if (learn == null) continue;
            try e.multiply(.product_back, .{ .rows = rows, .cols = w, .inner = s.vocab, .x = e.pull16, .x_line = wide, .w = weight, .w_line = thin, .out = e.d_picked + first * w * 4, .out_line = w });
            if (own.* == .param) try e.multiply(.product_grad, .{ .rows = s.vocab, .cols = w, .inner = rows, .x = e.pull16, .x_line = wide, .w = from, .w_line = thin, .out = e.params[own.param].g, .out_line = w, .to = .add });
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

    /// As model.sig's `read` and `draw`.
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
        const weight = try e.ready(if (s.tied) &e.m.table else &e.m.out, if (s.tied) e.table else e.out, s.vocab, w);
        const wide = lineOf(s.vocab);
        const thin = lineOf(w);
        var first: usize = 0;
        while (first < n) : (first += e.logit_rows) {
            const rows = @min(e.logit_rows, n - first);
            try e.multiply(.product, .{ .rows = rows, .cols = s.vocab, .inner = w, .x = e.picked16 + first * thin * 2, .x_line = thin, .w = weight, .w_line = thin, .out = e.logits, .out_line = wide });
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

    pub fn loss(e: *Engine, line: *const model.Line) Error!f64 {
        try e.start(line, null);
        try e.through(line, null);
        return e.wordLoss(line, e.between[e.m.shape.layers], null);
    }
    /// As model.sig's `train`: the loss, and the gradients are added up on
    /// the card.
    pub fn train(e: *Engine, line: *const model.Line, how: *const model.Learn) Error!f64 {
        try e.goUp(line, how);
        const total = try e.wordLoss(line, e.between[e.m.shape.layers], how);
        try e.goDown(line, how);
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
        if (e.m.table == .param) try e.tableBack(line);
    }
    fn workOf(e: *Engine, l: usize) *const Work {
        return &e.work[(l + e.work.len) -| e.m.shape.layers];
    }
    /// Each word's row gets the pulls of all its places, in their order.
    fn tableBack(e: *Engine, line: *const model.Line) Error!void {
        const n = line.tokens.len;
        const places = e.numbers[0..n];
        for (places, 0..) |*p, i| p.* = @intCast(i);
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
            const token = line.tokens[p];
            if (count == 0 or groups[count - 1][0] != token) {
                groups[count] = .{ token, @intCast(i), 0 };
                count += 1;
            }
            groups[count - 1][2] = @intCast(i + 1);
        }
        try e.d.put(e.groups, std.mem.sliceAsBytes(groups[0..count]));
        const w = e.m.shape.width;
        try e.d.run(.give, count * w, args(.{ e.dx, e.index, e.groups, e.params[e.m.table.param].g }, .{w}, .{}));
    }
};
