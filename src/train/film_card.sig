//! film_model.sig's Model on the card: the same passes, for adapters. What
//! stands before the first block (time, places, the caption's numbers) the
//! host's Model still makes. The stored weights are 4 to 16 bits on the card
//! and widened when their turn comes; blocks that do not fit wait in RAM.
//!
//! `see` and `learn` are used like the Model's, so that `picture_flow` takes
//! either; the gradients stay on the card, for `update`.
//!
//! The kernels of attention want as many queries as keys. So the clip looks at
//! the caption in chunks of as many tokens as the caption has places; the last
//! chunk is filled up with zeros, which nobody reads and which pull at nothing.
const std = @import("std");
const card = @import("card.sig");
const card_parts = @import("card_parts.sig");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const film_model = @import("film_model.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const picture_card = @import("picture_card.sig");
const Memory = @import("memory.sig").Memory;

const Device = card.Device;
const Host = film_model.Model(f32);
const How = film_model.How;
const Module = film_model.Module;
const module_count = film_model.module_count;
const no_param = model.no_param;
const lineOf = kernels.lineOf;
const args = kernels.args;
const lower = kernels.lower;
const upper = kernels.upper;
pub const Error = card_parts.Error;
pub const Bits = picture_card.Bits;

/// Why the card cannot take this shape, or null.
pub fn refusal(s: *const film_model.Shape) ?[]const u8 {
    if (s.head() > 128 or s.head() % 4 != 0) return "its heads have a size that the card's kernels do not take";
    if (s.width % 8 != 0 or s.inner % 8 != 0) return "its blocks have a size that the card's kernels do not take";
    return null;
}

pub const Plan = struct {
    /// Most tokens of a clip.
    tokens: usize,
    bits: Bits = .own,
    /// Blocks, from the first, whose weights wait in RAM and come to the card
    /// when it is their turn.
    away: usize = 0,
    /// Most of them that are fetched before their turn.
    ahead: usize = 2,
    dropout: bool = false,
    states: optimizer.Kind = .eight,
    /// The optimizer's memories wait in RAM; each comes for its step.
    states_away: bool = false,
};

pub const Engine = struct {
    d: Device,
    m: *Host,
    plan: Plan,
    lanes: usize = 0,

    // Places on the card. Of the stored weights and vectors:
    blocks: []Block = &.{},
    last: u64 = 0,
    last_bias: u64 = 0,
    last_scale: u64 = 0,
    last_shift: u64 = 0,
    turns: u64 = 0,
    /// The caption as the blocks see it, in lines of bf16.
    said: u64 = 0,
    params: []card_parts.State = &.{},
    /// Input of every block, and the last output.
    inputs: []u64 = &.{},
    end_at: u64 = 0,
    out: u64 = 0,
    w: Work = .{},
    // Rooms that every block uses.
    wide: u64 = 0,
    seen32: u64 = 0,
    y: u64 = 0,
    dx: u64 = 0,
    dh: u64 = 0,
    d_o: u64 = 0,
    d_c: u64 = 0,
    d16: u64 = 0,
    dz: u64 = 0,
    dq: u64 = 0,
    dk: u64 = 0,
    dv: u64 = 0,
    /// The pulls on the caption's keys and values, over all chunks.
    d_key: u64 = 0,
    d_value: u64 = 0,
    d_heads: u64 = 0,
    about: u64 = 0,
    /// Of the norms around the mean, there and back.
    middles: u64 = 0,
    middle_sums: u64 = 0,
    ones: u64 = 0,
    rms: u64 = 0,
    along: u64 = 0,
    ranks16: u64 = 0,
    dropped: u64 = 0,
    dropped_back: u64 = 0,

    // As card_parts.sig wants them.
    layer_bytes: usize = 0,
    /// Where a matrix of a block lies in its slot.
    offsets: [module_count]usize = @splat(0),
    slots: [card.most_slots]u64 = undefined,
    slot_count: usize = 0,
    holds: [card.most_slots]usize = @splat(card_parts.nobody),
    ahead: usize = 0,
    ram: []u8 = &.{},
    state_slots: [card.state_slots]u64 = @splat(0),
    state_holds: [card.state_slots]usize = @splat(card_parts.nobody),
    state_bytes: usize = 0,
    turning: [2]u64 = @splat(0),
    small: [3]u64 = @splat(0),
    length_at: u64 = 0,
    sums: u64 = 0,
    alike_bytes: u64 = 0,
    gradients: u64 = 0,
    gradient_bytes: usize = 0,
    stage: []u8 = &.{},
    numbers: []u32 = &.{},

    const Block = struct {
        linear: [module_count]u64 = @splat(0),
        bits: [module_count]Bits = @splat(.eight),
        bias: [module_count]u64 = @splat(0),
        gains: [4]u64 = @splat(0),
        scale: u64 = 0,
        shift: u64 = 0,
        /// The six rows, of this clip's time.
        six: u64 = 0,
    };
    /// What a block keeps for its way back. There is one: on the way back each
    /// block but the last goes there once more.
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
        ask0: u64 = 0,
        ask: u64 = 0,
        key0: u64 = 0,
        key: u64 = 0,
        value: u64 = 0,
        ask_log: u64 = 0,
        heard: u64 = 0,
        mid2: u64 = 0,
        h3: u64 = 0,
        g: u64 = 0,
        z: u64 = 0,
        ranks: [module_count]u64 = @splat(0),
    };
    const Common = card_parts.Parts(Engine);
    pub const push = Common.push;
    pub const pullWeights = Common.pullWeights;
    pub const pull = Common.pull;
    pub const gradient = Common.gradient;
    pub const forget = Common.forget;
    pub const square = Common.square;
    pub const squareOne = Common.squareOne;
    pub const clampGradient = Common.clampGradient;
    pub const update = Common.update;
    pub const stateRoom = Common.stateRoom;
    const matrixBytes = Common.matrixBytes;
    const multiply = Common.multiply;
    const convert = Common.convert;
    const forwardNorm = Common.forwardNorm;
    const normBack = Common.normBack;
    const plus = Common.plus;

    /// `m` has its weights and adapters, and is prepared for its start. Finds
    /// a place for everything on a device that only counts, so that the size
    /// is known: `e.d.used` afterwards.
    pub fn init(e: *Engine, memory: *Memory, m: *Host, plan: Plan) Error!void {
        e.* = .{ .d = .{ .kind = .counted, .size = std.math.maxInt(u64) }, .m = m, .plan = plan };
        const s = &m.shape;
        std.debug.assert(m.most >= plan.tokens);
        e.blocks = try memory.take(Block, s.layers);
        e.inputs = try memory.take(u64, s.layers);
        try Common.initLearning(e, memory, @max(@max(plan.tokens * s.head(), e.whole(plan.tokens)), 6 * s.width));
        e.ahead = @min(plan.ahead, card.most_slots - 1);
        try e.place();
    }
    /// After `init`: lets so many blocks wait in RAM.
    pub fn putAway(e: *Engine, count: usize) Error!void {
        e.plan.away = @min(count, e.blocks.len);
        e.d.used = 0;
        try e.place();
    }
    /// After `init`: the optimizer's memories wait in RAM.
    pub fn putStatesAway(e: *Engine) Error!void {
        e.plan.states_away = true;
        e.d.used = 0;
        try e.place();
    }
    /// After `init`: as few blocks as must be wait in RAM. False when it is
    /// too much for the card even so.
    pub fn fit(e: *Engine, room: u64) Error!bool {
        while (e.d.used > room) {
            if (e.plan.away == e.blocks.len) return false;
            try e.putAway(e.plan.away + 1);
        }
        return true;
    }
    pub fn ramBytes(e: *const Engine) usize {
        return e.statesAt() + e.state_bytes;
    }
    pub fn statesAt(e: *const Engine) usize {
        return e.plan.away * e.layer_bytes;
    }
    /// So many tokens in whole chunks.
    fn whole(e: *const Engine, tokens: usize) usize {
        return std.mem.alignForward(usize, tokens, e.m.shape.words);
    }
    fn place(e: *Engine) Error!void {
        const d = &e.d;
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        const n = e.whole(e.plan.tokens);
        e.lanes = if (s.head() <= 64) 64 else 128;
        // Blocks are alike, so that one fits in the place of another; with bits
        // of their own, each has room for 8.
        e.layer_bytes = 0;
        for (&m.blocks[0].linear, &e.offsets) |*x, *o| {
            o.* = e.layer_bytes;
            e.layer_bytes += std.mem.alignForward(usize, x.out * e.plan.bits.rowBytes(x.in), 256);
        }
        e.slot_count = @min(e.plan.away, @min(e.plan.ahead + 1, card.most_slots));
        for (e.slots[0..e.slot_count]) |*x| x.* = try d.take(e.layer_bytes);
        var ranks: [module_count]bool = @splat(false);
        for (m.blocks, e.blocks, 0..) |*from, *to, l| {
            for (&from.linear, &to.linear, &to.bits, &to.bias, &ranks) |*x, *o, *its, *bias, *r| {
                its.* = e.plan.bits.at(x);
                o.* = if (l < e.plan.away) 0 else try d.take(x.out * its.rowBytes(x.in));
                bias.* = try d.take(x.out * 4);
                if (x.a == no_param) continue;
                r.* = true;
                for ([_]u32{ x.a, x.b }) |i| e.params[i].w16 = try d.take(matrixBytes(m.params[i].rows, m.params[i].cols));
            }
            for (&to.gains) |*g| g.* = try d.take(w * 4);
            to.scale = try d.take(w * 4);
            to.shift = try d.take(w * 4);
            to.six = try d.take(6 * w * 4);
        }
        e.last = try d.take(matrixBytes(s.patch(), w));
        e.last_bias = try d.take(s.patch() * 4);
        e.last_scale = try d.take(w * 4);
        e.last_shift = try d.take(w * 4);
        e.turns = try d.take(n * s.head() * 4);
        e.said = try d.take(matrixBytes(s.words, w));
        try Common.placeLearning(e);
        const all = n * w * 4;
        for (e.inputs) |*x| x.* = try d.take(all);
        e.end_at = try d.take(all);
        e.out = try d.take(n * s.patch() * 4);
        const heads = s.heads * n * e.lanes * 2;
        const word_heads = s.heads * s.words * e.lanes * 2;
        const inner = matrixBytes(n, s.inner);
        inline for (.{ "q0", "k0", "mid", "ask0", "mid2" }) |name| @field(e.w, name) = try d.take(all);
        inline for (.{ "h", "seen", "h2", "heard", "h3" }) |name| @field(e.w, name) = try d.take(matrixBytes(n, w));
        // Queries and keys lie in two parts: large scores need it.
        inline for (.{ "q", "k", "ask" }) |name| @field(e.w, name) = try d.take(2 * heads);
        e.w.v = try d.take(heads);
        e.w.key0 = try d.take(s.words * w * 4);
        e.w.key = try d.take(2 * word_heads);
        e.w.value = try d.take(word_heads);
        inline for (.{ "log", "ask_log" }) |name| @field(e.w, name) = try d.take(s.heads * n * 4);
        inline for (.{ "g", "z" }) |name| @field(e.w, name) = try d.take(inner);
        for (&e.w.ranks, ranks) |*r, is| if (is) {
            r.* = try d.take(matrixBytes(n, m.rank));
        };
        inline for (.{ "seen32", "y", "dx", "dh", "d_o", "d_c", "dq", "dk", "dv" }) |name| @field(e, name) = try d.take(all);
        inline for (.{ "d_key", "d_value" }) |name| @field(e, name) = try d.take(s.words * w * 4);
        e.wide = if (e.plan.bits == .sixteen) 0 else try d.take(@max(matrixBytes(w, w), @max(matrixBytes(s.inner, w), matrixBytes(w, s.inner))));
        e.d16 = try d.take(matrixBytes(n, @max(s.inner, w)));
        e.dz = try d.take(n * s.inner * 4);
        e.d_heads = try d.take(heads);
        e.about = try d.take(s.heads * n * 8);
        inline for (.{ "middles", "middle_sums" }) |name| @field(e, name) = try d.take(n * 8);
        inline for (.{ "ones", "rms", "along" }) |name| @field(e, name) = try d.take(n * 4);
        e.ranks16 = try d.take(matrixBytes(n, m.rank));
        if (e.plan.dropout) {
            e.dropped = try d.take(matrixBytes(n, @max(s.inner, w)));
            e.dropped_back = try d.take(n * @max(s.inner, w) * 4);
        }
    }

    // ── To the card ─────────────────────────────────────────────────────

    /// Takes the real device and sends the weights there. The device has the
    /// bytes that `init` counted; `ram` has `ramBytes`.
    pub fn fill(e: *Engine, d: Device, ram: []u8) Error!void {
        e.d = d;
        e.ram = ram;
        std.debug.assert(ram.len >= e.ramBytes());
        try e.place();
        for (e.m.blocks, e.blocks, 0..) |*from, *to, l| {
            for (&from.linear, to.linear, to.bits, e.offsets, from.bias, to.bias) |*x, at, bits, offset, bias, bias_at| {
                try e.check();
                try e.send(x, bits, if (l < e.plan.away) .{ .ram = ram[l * e.layer_bytes + offset ..] } else .{ .card = at });
                try e.d.put(bias_at, std.mem.sliceAsBytes(bias));
            }
            for (from.gains, to.gains) |x, at| try e.d.put(at, std.mem.sliceAsBytes(x));
            try e.d.put(to.scale, std.mem.sliceAsBytes(from.scale));
            try e.d.put(to.shift, std.mem.sliceAsBytes(from.shift));
        }
        const s = &e.m.shape;
        try Common.sendPlain(e, e.m.last.weight, .{ .card = e.last }, s.patch(), s.width);
        try e.d.put(e.last_bias, std.mem.sliceAsBytes(e.m.last.bias));
        const ones: []f32 = @ptrCast(e.numbers[0..e.whole(e.plan.tokens)]);
        @memset(ones, 1);
        try e.d.put(e.ones, std.mem.sliceAsBytes(ones));
        try e.forget();
    }
    fn send(e: *Engine, x: *const Host.Linear, bits: Bits, to: Common.To) Error!void {
        const from = x.weight;
        const rows = x.out;
        const cols = x.in;
        if (bits == .sixteen) return Common.sendPlain(e, from, to, rows, cols);
        const size = bits.rowBytes(cols);
        const some = e.stage.len / size;
        var row: usize = 0;
        while (row < rows) : (row += some) {
            const now: usize = @min(some, rows - row);
            var part = from;
            part.above += row;
            if (!picture_card.pack(bits, e.m.pool, part, now, cols, e.stage)) return error.NotANumber;
            try Common.store(e, to, row * size, e.stage[0 .. now * size]);
        }
    }

    // ── Parts of a block ────────────────────────────────────────────────

    /// The matrix as the products read it.
    fn ready(e: *Engine, l: usize, module: Module) Error!u64 {
        const i = @backingInt(module);
        const x = &e.m.blocks[l].linear[i];
        const stored = if (l < e.plan.away) e.slots[Common.slotOf(e, l)] + e.offsets[i] else e.blocks[l].linear[i];
        const a = args(.{ stored, e.wide }, .{}, .{});
        switch (e.blocks[l].bits[i]) {
            .sixteen => return stored,
            .four => try e.d.run(.widen, x.out * x.in / 8, a),
            .six => try e.d.run(.widen_6, x.out * x.in / 8, a),
            .eight => try e.d.run(.widen_8, x.out * x.in / 8, a),
            .own => unreachable,
        }
        return e.wide;
    }
    fn drop(e: *Engine, l: usize, module: Module, how: *const How, x: u64, y: u64, kind: kernels.Type, cols: usize, n: usize) Error!void {
        const key = film_model.dropKey(how.key, l, module);
        const limit = Common.limitOf(how.dropout);
        const line = if (kind == .f32) cols else lineOf(cols);
        try e.d.run(.drop, n * line, args(.{ x, y }, .{ cols, line, line, @backingInt(kind), @intFromBool(kind == .f32), lower(key), upper(key), lower(limit), upper(limit) }, .{1 / (1 - how.dropout)}));
    }
    /// x as the adapter sees it.
    fn droppedOf(e: *Engine, l: usize, module: Module, how: *const How, x: u64, cols: usize, n: usize) Error!u64 {
        if (how.dropout == 0) return x;
        try e.drop(l, module, how, x, e.dropped, .bf16, cols, n);
        return e.dropped;
    }
    /// y = x through the matrix; x is bf16, y f32 without gaps or bf16.
    fn there(e: *Engine, l: usize, module: Module, x: u64, y: u64, to: kernels.Type, n: usize, how: *const How) Error!void {
        const i = @backingInt(module);
        const at = &e.m.blocks[l].linear[i];
        const line = lineOf(at.in);
        const r = e.m.rank;
        const thin = lineOf(r);
        const ranks = e.w.ranks[i];
        const adapter = at.a != no_param and e.m.adapted;
        if (adapter) {
            const from = try e.droppedOf(l, module, how, x, at.in, n);
            try e.multiply(.product, .{ .rows = n, .cols = r, .inner = at.in, .x = from, .x_line = line, .w = e.params[at.a].w16, .w_line = line, .out = ranks, .out_line = thin, .scale = e.m.scale, .to = .brain });
        }
        const w = try e.ready(l, module);
        try e.multiply(.product, .{ .rows = n, .cols = at.out, .inner = at.in, .x = x, .x_line = line, .w = w, .w_line = line, .out = y, .out_line = if (to == .f32) at.out else lineOf(at.out), .to = if (to == .f32) .put else .brain, .bias = e.blocks[l].bias[i], .x2 = ranks, .w2 = if (adapter) e.params[at.b].w16 else 0, .w2_line = thin, .inner2 = if (adapter) r else 0 });
    }
    /// dx = (dx +) the pull through the matrix, unless it is 0: nobody asks
    /// for it; the adapter's gradients as well. x and dy are bf16, dx f32.
    fn back(e: *Engine, l: usize, module: Module, x: u64, dy: u64, dx: u64, add: bool, n: usize, how: *const How) Error!void {
        const at = &e.m.blocks[l].linear[@backingInt(module)];
        const in = lineOf(at.in);
        const out = lineOf(at.out);
        const r = e.m.rank;
        const thin = lineOf(r);
        const adapter = at.a != no_param;
        const both = adapter and how.dropout == 0;
        if (adapter) {
            const a = &e.params[at.a];
            const b = &e.params[at.b];
            // The way there put the adapter's scale into the ranks.
            try e.multiply(.product_grad, .{ .rows = at.out, .cols = r, .inner = n, .x = dy, .x_line = out, .w = e.w.ranks[@backingInt(module)], .w_line = thin, .out = b.g, .out_line = r, .to = .add });
            try e.multiply(.product_back, .{ .rows = n, .cols = r, .inner = at.out, .x = dy, .x_line = out, .w = b.w16, .w_line = thin, .out = e.ranks16, .out_line = thin, .scale = e.m.scale, .to = .brain });
            const from = try e.droppedOf(l, module, how, x, at.in, n);
            try e.multiply(.product_grad, .{ .rows = r, .cols = at.in, .inner = n, .x = e.ranks16, .x_line = thin, .w = from, .w_line = in, .out = a.g, .out_line = at.in, .to = .add });
        }
        if (dx == 0) return;
        const w = try e.ready(l, module);
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = at.out, .x = dy, .x_line = out, .w = w, .w_line = in, .out = dx, .out_line = at.in, .to = if (add) .add else .put, .x2 = e.ranks16, .w2 = if (both) e.params[at.a].w16 else 0, .w2_line = in, .inner2 = if (both) r else 0 });
        if (!adapter or both) return;
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = r, .x = e.ranks16, .x_line = thin, .w = e.params[at.a].w16, .w_line = in, .out = e.dropped_back, .out_line = at.in });
        try e.drop(l, module, how, e.dropped_back, dx, .f32, at.in, n);
    }
    fn sort(e: *Engine, x: u64, turns: u64, out: u64, n: usize, fine: bool) Error!void {
        const s = &e.m.shape;
        try e.d.run(.sort, s.heads * n * e.lanes, args(.{ x, turns, 0, out }, .{ s.head(), s.heads, n, e.lanes, @intFromBool(fine) }, .{}));
    }
    fn attend(e: *Engine, which: enum { there, queries, keys }, n: usize, p: [8]u64) Error!void {
        const s = &e.m.shape;
        var a = args(.{}, .{ n, s.heads, 1, s.head(), 1, 1 }, .{1 / @sqrt(@as(f64, @floatFromInt(s.head())))});
        a.p = p;
        const big = e.lanes == 128;
        try e.d.team(switch (which) {
            .there => if (big) .attend_128 else .attend_64,
            .queries => if (big) .queries_back_128 else .queries_back_64,
            .keys => if (big) .keys_back_128 else .keys_back_64,
        }, teams.attentionBlocks(s.heads, n), 64 * n * e.lanes * @as(usize, if (which == .there) 4 else 7), a);
    }
    fn rowOf(e: *const Engine, l: usize, i: usize) u64 {
        return e.blocks[l].six + i * e.m.shape.width * 4;
    }
    /// Rows around their mean, times a scale and plus a shift, as bf16.
    fn centre(e: *Engine, x: u64, scale: u64, shift: u64, n: usize, y: u64) Error!void {
        const w = e.m.shape.width;
        try e.d.run(.middle, n, args(.{ x, e.middles }, .{w}, .{e.m.shape.eps}));
        try e.d.run(.centred, n * lineOf(w), args(.{ x, e.middles, scale, y, shift }, .{ w, lineOf(w) }, .{}));
    }
    /// dx += the pull through that.
    fn centreBack(e: *Engine, x: u64, scale: u64, n: usize, dy: u64, dx: u64) Error!void {
        const w = e.m.shape.width;
        try e.d.run(.middle, n, args(.{ x, e.middles }, .{w}, .{e.m.shape.eps}));
        try e.d.run(.middle_back, n, args(.{ x, e.middles, scale, dy, e.middle_sums }, .{w}, .{}));
        try e.d.run(.centred_back, n * w, args(.{ x, e.middles, scale, dy, e.middle_sums, e.d_c }, .{w}, .{}));
        try e.plus(dx, e.d_c, dx, n * w);
    }
    /// Each column by its number of the row `gate`.
    fn gated(e: *Engine, x: u64, gate: u64, n: usize, y: u64, kind: kernels.Type) Error!void {
        const w = e.m.shape.width;
        const line = if (kind == .f32) w else lineOf(w);
        try e.d.run(.scaled, n * line, args(.{ x, e.ones, gate, y }, .{ w, @backingInt(kind), line }, .{}));
    }

    fn blockThere(e: *Engine, l: usize, y: u64, how: *const How) Error!void {
        const s = &e.m.shape;
        const w = &e.w;
        const b = &e.blocks[l];
        const n = e.m.tokens;
        const x = e.inputs[l];
        const all = n * s.width;
        const row = s.width * 4;
        try e.centre(x, e.rowOf(l, 1), e.rowOf(l, 0), n, w.h);
        try e.there(l, .q, w.h, w.q0, .f32, n, how);
        try e.forwardNorm(w.q0, b.gains[0], s.width, n, e.y, .f32);
        try e.sort(e.y, e.turns, w.q, n, true);
        try e.there(l, .k, w.h, w.k0, .f32, n, how);
        try e.forwardNorm(w.k0, b.gains[1], s.width, n, e.y, .f32);
        try e.sort(e.y, e.turns, w.k, n, true);
        try e.there(l, .v, w.h, e.y, .f32, n, how);
        try e.sort(e.y, 0, w.v, n, false);
        try e.attend(.there, n, .{ w.q, w.k, w.v, e.seen32, w.log, 0, 0, 0 });
        try e.convert(.f32, e.seen32, w.seen, n, s.width, false);
        try e.there(l, .out, w.seen, e.y, .f32, n, how);
        try e.gated(e.y, e.rowOf(l, 2), n, w.mid, .f32);
        try e.plus(x, w.mid, w.mid, all);

        // The look at the caption, in chunks.
        const some = s.words;
        const rows = e.whole(n);
        try e.centre(w.mid, b.scale, b.shift, n, w.h2);
        try e.there(l, .cross_k, e.said, w.key0, .f32, some, how);
        try e.forwardNorm(w.key0, b.gains[3], s.width, some, e.y, .f32);
        try e.sort(e.y, 0, w.key, some, true);
        try e.there(l, .cross_v, e.said, e.y, .f32, some, how);
        try e.sort(e.y, 0, w.value, some, false);
        try e.there(l, .cross_q, w.h2, w.ask0, .f32, n, how);
        try e.forwardNorm(w.ask0, b.gains[2], s.width, n, e.y, .f32);
        if (rows > n) try e.d.zero(e.y + n * row, (rows - n) * row);
        for (0..rows / some) |c| {
            const ask = e.askOf(c);
            try e.sort(e.y + c * some * row, 0, ask, some, true);
            try e.attend(.there, some, .{ ask, w.key, w.value, e.seen32 + c * some * row, w.ask_log + c * s.heads * some * 4, 0, 0, 0 });
        }
        // Also what lies past the clip: the way back multiplies it by nothing,
        // and it must be numbers for that.
        try e.convert(.f32, e.seen32, w.heard, rows, s.width, false);
        try e.there(l, .cross_out, w.heard, e.y, .f32, n, how);
        try e.plus(w.mid, e.y, w.mid2, all);

        // Each token alone.
        try e.centre(w.mid2, e.rowOf(l, 4), e.rowOf(l, 3), n, w.h3);
        try e.there(l, .up, w.h3, w.g, .bf16, n, how);
        try e.d.run(.gate, n * lineOf(s.inner), args(.{ w.g, 0, w.z }, .{}, .{}));
        try e.there(l, .down, w.z, e.y, .f32, n, how);
        try e.gated(e.y, e.rowOf(l, 5), n, y, .f32);
        try e.plus(w.mid2, y, y, all);
    }
    fn askOf(e: *const Engine, chunk: usize) u64 {
        const s = &e.m.shape;
        return e.w.ask + chunk * s.heads * s.words * e.lanes * 4;
    }
    /// dx holds the pull on what the block gave, and then that on what it
    /// took. `w` is still that of this block.
    fn blockBack(e: *Engine, l: usize, how: *const How) Error!void {
        const s = &e.m.shape;
        const w = &e.w;
        const b = &e.blocks[l];
        const n = e.m.tokens;
        const d = e.d16;
        const row = s.width * 4;
        const wide_row = lineOf(s.width) * 2;
        // Each token alone.
        try e.gated(e.dx, e.rowOf(l, 5), n, d, .bf16);
        try e.back(l, .down, w.z, d, e.dz, false, n, how);
        const line = lineOf(s.inner);
        try e.d.run(.gate_back, n * line, args(.{ w.g, 0, e.dz, d, 0 }, .{ s.inner, line }, .{}));
        try e.back(l, .up, w.h3, d, e.dh, false, n, how);
        try e.centreBack(w.mid2, e.rowOf(l, 4), n, e.dh, e.dx);

        // The look at the caption, whose own numbers nobody changes.
        const some = s.words;
        const rows = e.whole(n);
        try e.convert(.f32, e.dx, d, n, s.width, false);
        try e.back(l, .cross_out, w.heard, d, e.d_o, false, n, how);
        if (rows > n) try e.d.zero(e.d_o + n * row, (rows - n) * row);
        inline for (.{ e.d_key, e.d_value }) |to| try e.d.zero(to, some * row);
        for (0..rows / some) |c| {
            const ask = e.askOf(c);
            const from = e.d_o + c * some * row;
            try e.d.run(.means, s.heads * some, args(.{ from, w.heard + c * some * wide_row, w.ask_log + c * s.heads * some * 4, e.about }, .{ s.head(), s.heads, some, lineOf(s.width) }, .{}));
            try e.sort(from, 0, e.d_heads, some, false);
            try e.attend(.queries, some, .{ ask, w.key, w.value, e.d_heads, e.about, 0, e.dq + c * some * row, 0 });
            try e.attend(.keys, some, .{ ask, w.key, w.value, e.d_heads, e.about, 0, e.dk, e.dv });
            try e.plus(e.d_key, e.dk, e.d_key, some * s.width);
            try e.plus(e.d_value, e.dv, e.d_value, some * s.width);
        }
        try e.convert(.f32, e.d_value, d, some, s.width, false);
        try e.back(l, .cross_v, e.said, d, 0, false, some, how);
        try e.normBack(w.key0, b.gains[3], s.width, some, e.d_key, e.d_o, false);
        try e.convert(.f32, e.d_o, d, some, s.width, false);
        try e.back(l, .cross_k, e.said, d, 0, false, some, how);
        try e.normBack(w.ask0, b.gains[2], s.width, n, e.dq, e.d_o, false);
        try e.convert(.f32, e.d_o, d, n, s.width, false);
        try e.back(l, .cross_q, w.h2, d, e.dh, false, n, how);
        try e.centreBack(w.mid, b.scale, n, e.dh, e.dx);

        // The clip's look at itself.
        try e.gated(e.dx, e.rowOf(l, 2), n, d, .bf16);
        try e.back(l, .out, w.seen, d, e.d_o, false, n, how);
        try e.d.run(.means, s.heads * n, args(.{ e.d_o, w.seen, w.log, e.about }, .{ s.head(), s.heads, n, lineOf(s.width) }, .{}));
        try e.sort(e.d_o, 0, e.d_heads, n, false);
        try e.attend(.queries, n, .{ w.q, w.k, w.v, e.d_heads, e.about, 0, e.dq, 0 });
        try e.attend(.keys, n, .{ w.q, w.k, w.v, e.d_heads, e.about, 0, e.dk, e.dv });
        for ([_]Module{ .q, .k }, [_]u64{ e.dq, e.dk }, [_]u64{ w.q0, w.k0 }, b.gains[0..2]) |module, pulls, before, gain| {
            try e.d.run(.turn_back, n * s.width, args(.{ pulls, e.turns, 0, e.y }, .{ s.head(), s.heads, @backingInt(kernels.Type.f32), s.width }, .{}));
            try e.normBack(before, gain, s.width, n, e.y, e.d_o, false);
            try e.convert(.f32, e.d_o, d, n, s.width, false);
            try e.back(l, module, w.h, d, e.dh, module == .k, n, how);
        }
        try e.convert(.f32, e.dv, d, n, s.width, false);
        try e.back(l, .v, w.h, d, e.dh, true, n, how);
        try e.centreBack(e.inputs[l], e.rowOf(l, 1), n, e.dh, e.dx);
    }

    // ── The whole ───────────────────────────────────────────────────────

    fn check(e: *Engine) Error!void {
        if (e.m.stop) |s| if (s.ask(s.context)) return error.Stopped;
    }
    /// Where what block `l` gives is taken up.
    fn next(e: *const Engine, l: usize) u64 {
        return if (l + 1 == e.blocks.len) e.end_at else e.inputs[l + 1];
    }
    fn begin(e: *Engine, item: *const Host.Item) Error!void {
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        std.debug.assert(item.frames * item.high * item.wide <= e.plan.tokens);
        m.begin(item);
        for (m.six, e.blocks) |x, *b| try e.d.put(b.six, std.mem.sliceAsBytes(x));
        try e.d.put(e.last_scale, std.mem.sliceAsBytes(m.last_scale));
        try e.d.put(e.last_shift, std.mem.sliceAsBytes(m.last_shift));
        const room: [*]f32 = @ptrCast(e.numbers.ptr);
        const pairs = m.tokens * s.head() / 2;
        for (m.cos[0..pairs], m.sin[0..pairs], 0..) |c, n, i| {
            room[2 * i] = c;
            room[2 * i + 1] = n;
        }
        try e.d.put(e.turns, std.mem.sliceAsBytes(room[0 .. 2 * pairs]));
        try e.d.put(e.d_key, std.mem.sliceAsBytes(m.said));
        try e.convert(.f32, e.d_key, e.said, s.words, w, false);
        try e.d.put(e.inputs[0], std.mem.sliceAsBytes(m.inputs[0][0 .. m.tokens * w]));
    }
    /// As film_model.sig's.
    pub fn see(e: *Engine, item: *const Host.Item, how: *const How) Error![]const f32 {
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        std.debug.assert(how.dropout == 0 or e.plan.dropout);
        try e.begin(item);
        for (0..e.blocks.len) |l| {
            try e.check();
            try Common.begin(e, l, .up);
            try e.blockThere(l, e.next(l), how);
            try Common.end(e, l);
        }
        const n = m.tokens;
        try e.centre(e.end_at, e.last_scale, e.last_shift, n, e.d16);
        // The other way round: from the noise to the clip.
        try e.multiply(.product, .{ .rows = n, .cols = s.patch(), .inner = w, .x = e.d16, .x_line = lineOf(w), .w = e.last, .w_line = lineOf(w), .out = e.out, .out_line = s.patch(), .bias = e.last_bias });
        const got = m.out[0 .. n * s.patch()];
        try e.d.get(std.mem.sliceAsBytes(got), e.out);
        for (got) |*v| v.* = -v.*;
        return got;
    }
    /// As film_model.sig's; the gradients are added up on the card.
    pub fn learn(e: *Engine, pulls: []const f32, how: *const How) Error!void {
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        const n = m.tokens;
        const patch = s.patch();
        std.debug.assert(m.adapted and pulls.len == n * patch);
        try e.d.put(e.out, std.mem.sliceAsBytes(pulls));
        try e.convert(.f32, e.out, e.d16, n, patch, false);
        try e.multiply(.product_back, .{ .rows = n, .cols = w, .inner = patch, .x = e.d16, .x_line = lineOf(patch), .w = e.last, .w_line = lineOf(w), .out = e.d_o, .out_line = w, .scale = -1 });
        try e.d.zero(e.dx, n * w * 4);
        try e.centreBack(e.end_at, e.last_scale, n, e.d_o, e.dx);
        var l = e.blocks.len;
        while (l > 0) {
            l -= 1;
            if (!m.learnsAt(l)) return;
            try e.check();
            try Common.begin(e, l, .down);
            // The last block's work is still there.
            if (l + 1 < e.blocks.len) try e.blockThere(l, e.dh, how);
            try e.blockBack(l, how);
            try Common.end(e, l);
        }
    }
};
