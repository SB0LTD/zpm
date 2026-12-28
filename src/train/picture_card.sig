//! picture_model.sig's Model on the card: the same passes, for adapters.
//! What stands before the first block (time, places, the caption's numbers)
//! the host's Model still makes. The stored weights are 4 to 16 bits on the
//! card and widened when their turn comes; blocks that do not fit wait in RAM.
//!
//! `see` and `learn` are used like the Model's, so that `picture_flow` takes
//! either; the gradients stay on the card, for `update`.
const std = @import("std");
const card = @import("card.sig");
const card_parts = @import("card_parts.sig");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const load = @import("load.sig");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const picture_model = @import("picture_model.sig");
const quantize = @import("model_export").quantize;
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

const Device = card.Device;
const Host = picture_model.Model(f32);
const How = picture_model.How;
const Module = picture_model.Module;
const module_count = picture_model.module_count;
const no_param = model.no_param;
const lineOf = kernels.lineOf;
const args = kernels.args;
const lower = kernels.lower;
const upper = kernels.upper;
pub const Error = card_parts.Error;

/// Why the card cannot take this shape, or null.
pub fn refusal(s: *const picture_model.Shape) ?[]const u8 {
    if (s.head() > 128 or s.head() % 4 != 0) return "its heads have a size that the card's kernels do not take";
    if (s.width % 8 != 0 or s.inner % 8 != 0) return "its blocks have a size that the card's kernels do not take";
    return null;
}

/// How the stored weights lie on the card: q4_0, q6_k, q8_0 or bf16. Lines
/// that do not end with a block are always 16 bits.
pub const Bits = enum {
    four,
    six,
    eight,
    sixteen,
    /// Each matrix as the file has it, q6_k or q8_0; others in 8. A file that
    /// is called Q6_K often has both.
    own,
    fn of(b: Bits, cols: usize) Bits {
        const kind: Bits = if (b == .own) .eight else b;
        return if (cols % @as(usize, if (kind == .six) 256 else 32) == 0) kind else .sixteen;
    }
    /// Of this matrix.
    pub fn at(b: Bits, x: *const Host.Linear) Bits {
        return if (b == .own and lies(x.weight, .q6_k)) .six else b.of(x.in);
    }
    pub fn rowBytes(b: Bits, cols: usize) usize {
        return switch (b.of(cols)) {
            .four => cols / 32 * 18,
            .six => cols / 256 * 210,
            .eight => cols / 32 * 34,
            .sixteen => lineOf(cols) * 2,
            .own => unreachable,
        };
    }
};
/// Are the rows' own bytes blocks of this kind?
pub fn lies(x: matrix.Rows(f32), kind: quantize.Type) bool {
    return x.kind == .boxed and x.type == kind and x.pairs == 0 and x.more == null;
}

pub const Plan = struct {
    /// Most tokens of a picture, and most words.
    tokens: usize,
    words: usize,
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
    /// What the time makes of all gains: [block][4][width], and the last.
    gains: u64 = 0,
    last_scale: u64 = 0,
    turns: u64 = 0,
    params: []card_parts.State = &.{},
    /// Input of every block, and the last output.
    inputs: []u64 = &.{},
    end_at: u64 = 0,
    out: u64 = 0,
    w: Work = .{},
    // Rooms that every block uses.
    wide: u64 = 0,
    seen32: u64 = 0,
    z: u64 = 0,
    y: u64 = 0,
    dx: u64 = 0,
    dh: u64 = 0,
    d_o: u64 = 0,
    d16: [2]u64 = @splat(0),
    dz: u64 = 0,
    dq: u64 = 0,
    dk: u64 = 0,
    dv: u64 = 0,
    d_heads: u64 = 0,
    about: u64 = 0,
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
    gradients: u64 = 0,
    gradient_bytes: usize = 0,
    alike_bytes: u64 = 0,
    stage: []u8 = &.{},
    numbers: []u32 = &.{},
    /// Queries and keys in two parts, 16 bits of precision for the scores.
    /// Some blocks have numbers above 100 in both, too large for the 8 of bf16.
    fine: bool = true,

    /// Is shown where every step within a block lies, to compare it.
    watch: ?struct { context: *anyopaque, see: *const fn (*anyopaque, []const u8, u64, Lies, usize) Error!void } = null,

    /// f32 without gaps; bf16 in lines; bf16 as [head][token][lanes].
    pub const Lies = enum { plain, lines, heads };
    const Block = struct { linear: [module_count]u64 = @splat(0), bits: [module_count]Bits = @splat(.eight), q: u64 = 0, k: u64 = 0 };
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
        o: u64 = 0,
        mid: u64 = 0,
        h2: u64 = 0,
        g: u64 = 0,
        u: u64 = 0,
        o2: u64 = 0,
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
        std.debug.assert(m.most_picture >= s.padded(plan.tokens) and m.most_words >= s.padded(plan.words));
        e.blocks = try memory.take(Block, s.blocks());
        e.inputs = try memory.take(u64, s.blocks());
        const n = s.padded(plan.tokens) + s.padded(plan.words);
        try Common.initLearning(e, memory, @max(n * s.head(), 4 * s.width * s.blocks()));
        e.ahead = @min(plan.ahead, card.most_slots - 1);
        try e.place();
    }
    /// After `init`: lets so many blocks wait in RAM.
    pub fn putAway(e: *Engine, blocks: usize) Error!void {
        e.plan.away = @min(blocks, e.blocks.len);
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
    fn place(e: *Engine) Error!void {
        const d = &e.d;
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        const picture = s.padded(e.plan.tokens);
        const words = s.padded(e.plan.words);
        const n = picture + words;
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
            for (&from.linear, &to.linear, &to.bits, &ranks) |*x, *o, *its, *r| {
                its.* = e.plan.bits.at(x);
                o.* = if (l < e.plan.away) 0 else try d.take(x.out * its.rowBytes(x.in));
                if (x.a == no_param) continue;
                r.* = true;
                for ([_]u32{ x.a, x.b }) |i| e.params[i].w16 = try d.take(matrixBytes(m.params[i].rows, m.params[i].cols));
            }
            to.q = try d.take(s.head() * 4);
            to.k = try d.take(s.head() * 4);
        }
        e.last = try d.take(matrixBytes(s.patch, w));
        e.last_bias = try d.take(s.patch * 4);
        e.gains = try d.take(m.blocks.len * 4 * w * 4);
        e.last_scale = try d.take(w * 4);
        e.turns = try d.take(n * s.head() * 4);
        try Common.placeLearning(e);
        for (e.inputs, 0..) |*x, l| x.* = try d.take(w * 4 * (if (l < s.refiners) picture else if (l < 2 * s.refiners) words else n));
        e.end_at = try d.take(n * w * 4);
        e.out = try d.take(picture * s.patch * 4);
        const all = n * w * 4;
        const heads = s.heads * n * e.lanes * 2;
        const inner = matrixBytes(n, s.inner);
        inline for (.{ "q0", "k0", "o", "mid", "o2" }) |name| @field(e.w, name) = try d.take(all);
        inline for (.{ "h", "h2", "seen" }) |name| @field(e.w, name) = try d.take(matrixBytes(n, w));
        inline for (.{ "q", "k" }) |name| @field(e.w, name) = try d.take(2 * heads);
        e.w.v = try d.take(heads);
        inline for (.{ "g", "u" }) |name| @field(e.w, name) = try d.take(inner);
        e.w.log = try d.take(s.heads * n * 4);
        for (&e.w.ranks, ranks) |*r, is| if (is) {
            r.* = try d.take(matrixBytes(n, m.rank));
        };
        inline for (.{ "seen32", "y", "dx", "dh", "d_o", "dq", "dk", "dv" }) |name| @field(e, name) = try d.take(all);
        e.wide = if (e.plan.bits == .sixteen) 0 else try d.take(@max(matrixBytes(s.width, s.width), @max(matrixBytes(s.inner, s.width), matrixBytes(s.width, s.inner))));
        e.z = try d.take(inner);
        for (&e.d16) |*x| x.* = try d.take(matrixBytes(n, @max(s.inner, w)));
        e.dz = try d.take(n * s.inner * 4);
        e.d_heads = try d.take(heads);
        e.about = try d.take(@max(s.heads, 2) * n * 8 + 256);
        e.rms = try d.take(n * s.heads * 4);
        e.along = try d.take(n * s.heads * 4);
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
            for (&from.linear, to.linear, to.bits, e.offsets) |*x, at, bits, offset| {
                try e.check();
                try e.send(x, bits, if (l < e.plan.away) .{ .ram = ram[l * e.layer_bytes + offset ..] } else .{ .card = at });
            }
            try e.d.put(to.q, std.mem.sliceAsBytes(from.q));
            try e.d.put(to.k, std.mem.sliceAsBytes(from.k));
        }
        try Common.sendPlain(e, e.m.last.weight, .{ .card = e.last }, e.m.shape.patch, e.m.shape.width);
        try e.d.put(e.last_bias, std.mem.sliceAsBytes(e.m.last.bias));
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
            if (!pack(bits, e.m.pool, part, now, cols, e.stage)) return error.NotANumber;
            try Common.store(e, to, row * size, e.stage[0 .. now * size]);
        }
    }

    // ── Parts of a block ────────────────────────────────────────────────

    /// Where a matrix lies, lines of `lineOf` bf16, until the next is asked for.
    pub fn matrixAt(e: *Engine, l: usize, module: Module) Error!u64 {
        try Common.begin(e, l, .up);
        const x = try e.ready(l, module);
        try Common.end(e, l);
        return x;
    }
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
        const key = Host.dropKey(how.key, l, module);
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
        const at = &e.m.blocks[l].linear[@backingInt(module)];
        const line = lineOf(at.in);
        const r = e.m.rank;
        const thin = lineOf(r);
        const ranks = e.w.ranks[@backingInt(module)];
        const adapter = at.a != no_param and e.m.adapted;
        if (adapter) {
            const from = try e.droppedOf(l, module, how, x, at.in, n);
            try e.multiply(.product, .{ .rows = n, .cols = r, .inner = at.in, .x = from, .x_line = line, .w = e.params[at.a].w16, .w_line = line, .out = ranks, .out_line = thin, .scale = e.m.scale, .to = .brain });
        }
        const w = try e.ready(l, module);
        try e.multiply(.product, .{ .rows = n, .cols = at.out, .inner = at.in, .x = x, .x_line = line, .w = w, .w_line = line, .out = y, .out_line = if (to == .f32) at.out else lineOf(at.out), .to = if (to == .f32) .put else .brain, .x2 = ranks, .w2 = if (adapter) e.params[at.b].w16 else 0, .w2_line = thin, .inner2 = if (adapter) r else 0 });
    }
    /// dx = (dx +) the pull through the matrix; the adapter's gradients as
    /// well. x and dy are bf16, dx f32.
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
        const w = try e.ready(l, module);
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = at.out, .x = dy, .x_line = out, .w = w, .w_line = in, .out = dx, .out_line = at.in, .to = if (add) .add else .put, .x2 = e.ranks16, .w2 = if (both) e.params[at.a].w16 else 0, .w2_line = in, .inner2 = if (both) r else 0 });
        if (!adapter or both) return;
        try e.multiply(.product_back, .{ .rows = n, .cols = at.in, .inner = r, .x = e.ranks16, .x_line = thin, .w = e.params[at.a].w16, .w_line = in, .out = e.dropped_back, .out_line = at.in });
        try e.drop(l, module, how, e.dropped_back, dx, .f32, at.in, n);
    }
    /// The turns of the block's first token; every token has its own.
    fn turnsOf(e: *const Engine, l: usize) u64 {
        return e.turns + e.m.span(l).first * e.m.shape.head() * 4;
    }
    fn sort(e: *Engine, x: u64, turns: u64, out: u64, n: usize, fine: bool) Error!void {
        const s = &e.m.shape;
        try e.d.run(.sort, s.heads * n * e.lanes, args(.{ x, turns, 0, out }, .{ s.head(), s.heads, n, e.lanes, @intFromBool(fine) }, .{}));
    }
    fn attend(e: *Engine, which: enum { there, queries, keys }, n: usize, p: [8]u64) Error!void {
        const s = &e.m.shape;
        var a = args(.{}, .{ n, s.heads, 1, s.head(), 1, @intFromBool(e.fine) }, .{1 / @sqrt(@as(f64, @floatFromInt(s.head())))});
        a.p = p;
        const big = e.lanes == 128;
        try e.d.team(switch (which) {
            .there => if (big) .attend_128 else .attend_64,
            .queries => if (big) .queries_back_128 else .queries_back_64,
            .keys => if (big) .keys_back_128 else .keys_back_64,
        }, teams.attentionBlocks(s.heads, n), 64 * n * e.lanes * @as(usize, switch (which) {
            .there => if (e.fine) 4 else 2,
            .queries => if (e.fine) 7 else 4,
            .keys => if (e.fine) 7 else 4,
        }), a);
    }
    fn gainOf(e: *const Engine, l: usize, i: usize) u64 {
        return e.gains + (l * 4 + i) * e.m.shape.width * 4;
    }

    fn show(e: *Engine, name: []const u8, x: u64, how: Lies, cols: usize) Error!void {
        if (e.watch) |w| try w.see(w.context, name, x, how, cols);
    }
    /// Block `l` alone, from its input to `y`.
    pub fn goThere(e: *Engine, l: usize, y: u64, how: *const How) Error!void {
        try Common.begin(e, l, .up);
        try e.blockThere(l, y, how);
        try Common.end(e, l);
    }
    /// The same back, right after it: from the pull in `dx` to `dx`.
    pub fn goBack(e: *Engine, l: usize, dx: u64, how: *const How) Error!void {
        try Common.begin(e, l, .up);
        try e.blockBack(l, dx, how);
        try Common.end(e, l);
    }
    fn blockThere(e: *Engine, l: usize, y: u64, how: *const How) Error!void {
        const s = &e.m.shape;
        const w = &e.w;
        const b = &e.blocks[l];
        const n = e.m.span(l).n;
        const x = e.inputs[l];
        const all = n * s.width;
        try e.forwardNorm(x, e.gainOf(l, 0), s.width, n, w.h, .bf16);
        try e.there(l, .q, w.h, w.q0, .f32, n, how);
        try e.forwardNorm(w.q0, b.q, s.head(), n * s.heads, e.y, .f32);
        try e.sort(e.y, e.turnsOf(l), w.q, n, e.fine);
        try e.there(l, .k, w.h, w.k0, .f32, n, how);
        try e.forwardNorm(w.k0, b.k, s.head(), n * s.heads, e.y, .f32);
        try e.sort(e.y, e.turnsOf(l), w.k, n, e.fine);
        try e.there(l, .v, w.h, e.y, .f32, n, how);
        try e.sort(e.y, 0, w.v, n, false);
        try e.attend(.there, n, .{ w.q, w.k, w.v, e.seen32, w.log, 0, 0, 0 });
        try e.convert(.f32, e.seen32, w.seen, n, s.width, false);
        try e.there(l, .out, w.seen, w.o, .f32, n, how);
        try e.forwardNorm(w.o, e.gainOf(l, 1), s.width, n, w.mid, .f32);
        try e.plus(x, w.mid, w.mid, all);
        try e.forwardNorm(w.mid, e.gainOf(l, 2), s.width, n, w.h2, .bf16);
        try e.there(l, .w1, w.h2, w.g, .bf16, n, how);
        try e.there(l, .w3, w.h2, w.u, .bf16, n, how);
        try e.d.run(.gate, n * lineOf(s.inner), args(.{ w.g, w.u, e.z }, .{}, .{}));
        try e.there(l, .w2, e.z, w.o2, .f32, n, how);
        try e.forwardNorm(w.o2, e.gainOf(l, 3), s.width, n, y, .f32);
        try e.plus(w.mid, y, y, all);
        if (e.watch == null) return;
        inline for (.{ "h", "seen", "h2" }) |name| try e.show(name, @field(w, name), .lines, s.width);
        inline for (.{ "q0", "k0", "o", "mid", "o2" }) |name| try e.show(name, @field(w, name), .plain, s.width);
        inline for (.{ "q", "k", "v" }) |name| try e.show(name, @field(w, name), .heads, s.width);
        inline for (.{ "g", "u" }) |name| try e.show(name, @field(w, name), .lines, s.inner);
        try e.show("z", e.z, .lines, s.inner);
        try e.show("gives", y, .plain, s.width);
    }
    /// dx holds the pull on what the block gave, and then that on what it
    /// took. `w` and `z` are still those of this block.
    fn blockBack(e: *Engine, l: usize, dx: u64, how: *const How) Error!void {
        const s = &e.m.shape;
        const w = &e.w;
        const b = &e.blocks[l];
        const n = e.m.span(l).n;
        const d = e.d16[0];
        // The feed-forward half.
        try e.normBack(w.o2, e.gainOf(l, 3), s.width, n, dx, e.d_o, false);
        try e.show("pull on o2", e.d_o, .plain, s.width);
        try e.convert(.f32, e.d_o, d, n, s.width, false);
        try e.back(l, .w2, e.z, d, e.dz, false, n, how);
        try e.show("pull on z", e.dz, .plain, s.inner);
        const line = lineOf(s.inner);
        try e.d.run(.gate_back, n * line, args(.{ w.g, w.u, e.dz, e.d16[0], e.d16[1] }, .{ s.inner, line }, .{}));
        try e.show("pull on g", e.d16[0], .lines, s.inner);
        try e.show("pull on u", e.d16[1], .lines, s.inner);
        try e.back(l, .w1, w.h2, e.d16[0], e.dh, false, n, how);
        try e.back(l, .w3, w.h2, e.d16[1], e.dh, true, n, how);
        try e.show("pull on h2", e.dh, .plain, s.width);
        try e.normBack(w.mid, e.gainOf(l, 2), s.width, n, e.dh, dx, true);
        try e.show("pull on mid", dx, .plain, s.width);
        // The attention half.
        try e.normBack(w.o, e.gainOf(l, 1), s.width, n, dx, e.d_o, false);
        try e.show("pull on o", e.d_o, .plain, s.width);
        try e.convert(.f32, e.d_o, d, n, s.width, false);
        try e.back(l, .out, w.seen, d, e.d_o, false, n, how);
        try e.show("pull on seen", e.d_o, .plain, s.width);
        try e.d.run(.means, s.heads * n, args(.{ e.d_o, w.seen, w.log, e.about }, .{ s.head(), s.heads, n, lineOf(s.width) }, .{}));
        try e.sort(e.d_o, 0, e.d_heads, n, false);
        try e.attend(.queries, n, .{ w.q, w.k, w.v, e.d_heads, e.about, 0, e.dq, 0 });
        try e.attend(.keys, n, .{ w.q, w.k, w.v, e.d_heads, e.about, 0, e.dk, e.dv });
        for ([_]u64{ e.dq, e.dk, e.dv }, [_][]const u8{ "pull on q", "pull on k", "pull on v" }) |at, name| try e.show(name, at, .plain, s.width);
        for ([_]Module{ .q, .k }, [_]u64{ e.dq, e.dk }, [_]u64{ w.q0, w.k0 }, [_]u64{ b.q, b.k }) |module, pulls, before, gain| {
            try e.d.run(.turn_back, n * s.width, args(.{ pulls, e.turnsOf(l), 0, e.y }, .{ s.head(), s.heads, @backingInt(kernels.Type.f32), s.width }, .{}));
            try e.normBack(before, gain, s.head(), n * s.heads, e.y, e.d_o, false);
            try e.show(if (module == .q) "pull on q0" else "pull on k0", e.d_o, .plain, s.width);
            try e.convert(.f32, e.d_o, d, n, s.width, false);
            try e.back(l, module, w.h, d, e.dh, module == .k, n, how);
        }
        try e.convert(.f32, e.dv, d, n, s.width, false);
        try e.back(l, .v, w.h, d, e.dh, true, n, how);
        try e.show("pull on h", e.dh, .plain, s.width);
        try e.normBack(e.inputs[l], e.gainOf(l, 0), s.width, n, e.dh, dx, true);
        try e.show("pull on its input", dx, .plain, s.width);
    }

    // ── The whole ───────────────────────────────────────────────────────

    fn check(e: *Engine) Error!void {
        if (e.m.stop) |s| if (s.ask(s.context)) return error.Stopped;
    }
    /// Where what block `l` gives is taken up.
    pub fn next(e: *const Engine, l: usize) u64 {
        const r = e.m.shape.refiners;
        if (l + 1 == e.blocks.len) return e.end_at;
        if (l + 1 == r) return e.inputs[2 * r];
        if (l + 1 == 2 * r) return e.inputs[2 * r] + e.pictureBytes();
        return e.inputs[l + 1];
    }
    fn pictureBytes(e: *const Engine) usize {
        return e.m.picture * e.m.shape.width * 4;
    }
    pub fn begin(e: *Engine, item: *const Host.Item) Error!void {
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        std.debug.assert(item.high * item.wide <= e.plan.tokens and item.words.len / s.word_width <= e.plan.words);
        m.begin(item);
        const room: [*]f32 = @ptrCast(e.numbers.ptr);
        for (m.gains, 0..) |*four, l| for (four, 0..) |g, i| @memcpy(room[(l * 4 + i) * w ..][0..w], g);
        try e.d.put(e.gains, std.mem.sliceAsBytes(room[0 .. m.gains.len * 4 * w]));
        try e.d.put(e.last_scale, std.mem.sliceAsBytes(m.last_scale));
        const pairs = (m.picture + m.words) * s.head() / 2;
        for (m.cos[0..pairs], m.sin[0..pairs], 0..) |c, n, i| {
            room[2 * i] = c;
            room[2 * i + 1] = n;
        }
        try e.d.put(e.turns, std.mem.sliceAsBytes(room[0 .. 2 * pairs]));
        const picture = m.picture * w;
        const words = m.words * w;
        try e.d.put(e.inputs[0], std.mem.sliceAsBytes(m.inputs[0][0..picture]));
        const r = s.refiners;
        if (r == 0) {
            try e.d.put(e.inputs[0] + e.pictureBytes(), std.mem.sliceAsBytes(m.inputs[0][picture..][0..words]));
        } else try e.d.put(e.inputs[r], std.mem.sliceAsBytes(m.inputs[r][0..words]));
    }
    /// As picture_model.sig's.
    pub fn see(e: *Engine, item: *const Host.Item, how: *const How) Error![]const f32 {
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        std.debug.assert(how.dropout == 0 or e.plan.dropout);
        try e.begin(item);
        for (0..e.blocks.len) |l| {
            try e.check();
            try e.goThere(l, e.next(l), how);
        }
        const n = m.tokens;
        try e.d.run(.middle, n, args(.{ e.end_at, e.about }, .{w}, .{1e-6}));
        try e.d.run(.centred, n * lineOf(w), args(.{ e.end_at, e.about, e.last_scale, e.d16[0] }, .{ w, lineOf(w) }, .{}));
        try e.multiply(.product, .{ .rows = n, .cols = s.patch, .inner = w, .x = e.d16[0], .x_line = lineOf(w), .w = e.last, .w_line = lineOf(w), .out = e.out, .out_line = s.patch, .bias = e.last_bias });
        const got = m.out[0 .. n * s.patch];
        try e.d.get(std.mem.sliceAsBytes(got), e.out);
        return got;
    }
    /// As picture_model.sig's; the gradients are added up on the card.
    pub fn learn(e: *Engine, pulls: []const f32, how: *const How) Error!void {
        const m = e.m;
        const r = m.shape.refiners;
        try e.beginBack(pulls);
        var l = e.blocks.len;
        while (l > 0) {
            l -= 1;
            // Those of the picture and of the caption part here.
            if (!m.learnsAt(l)) {
                if (l < r or l >= 2 * r) return;
                continue;
            }
            try e.check();
            try Common.begin(e, l, .down);
            // The last block's work is still there.
            if (l + 1 < e.blocks.len) try e.blockThere(l, e.dh, how);
            try e.blockBack(l, e.dx + if (l >= r and l < 2 * r) e.pictureBytes() else 0, how);
            try Common.end(e, l);
        }
    }
    /// The pull on what the last block gave, in `dx`.
    pub fn beginBack(e: *Engine, pulls: []const f32) Error!void {
        const m = e.m;
        const s = &m.shape;
        const w = s.width;
        const n = m.tokens;
        std.debug.assert(m.adapted and pulls.len == n * s.patch);
        try e.d.put(e.out, std.mem.sliceAsBytes(pulls));
        try e.convert(.f32, e.out, e.d16[0], n, s.patch, false);
        try e.multiply(.product_back, .{ .rows = n, .cols = w, .inner = s.patch, .x = e.d16[0], .x_line = lineOf(s.patch), .w = e.last, .w_line = lineOf(w), .out = e.d_o, .out_line = w });
        try e.d.zero(e.dx, (m.picture + m.words) * w * 4);
        // `about` is another block's by now.
        const means = e.about;
        const sums = e.about + std.mem.alignForward(usize, n * 8, 256);
        try e.d.run(.middle, n, args(.{ e.end_at, means }, .{w}, .{1e-6}));
        try e.d.run(.middle_back, n, args(.{ e.end_at, means, e.last_scale, e.d_o, sums }, .{w}, .{}));
        try e.d.run(.centred_back, n * w, args(.{ e.end_at, means, e.last_scale, e.d_o, sums, e.dx }, .{w}, .{}));
    }
};

/// Rows packed to 4, 6 or 8 bits; those that the file has so already, in 6 or
/// 8, are copied.
/// False when there is something that is no number.
pub fn pack(bits: Bits, pool: *Pool, from: matrix.Rows(f32), rows: usize, cols: usize, to: []u8) bool {
    if (bits == .four) return load.pack(pool, from, rows, cols, .q4_0, to);
    if (bits == .six) return packSix(pool, from, rows, cols, to);
    std.debug.assert(bits == .eight);
    const Job = struct {
        from: matrix.Rows(f32),
        cols: usize,
        to: []u8,
        bad: *std.atomic.Value(bool),
        pub fn run(p: *const @This(), row: usize) void {
            const out = p.to[row * (p.cols / 32 * 34) ..];
            if (lies(p.from, .q8_0)) {
                const own = out[0 .. p.cols / 32 * 34];
                @memcpy(own, p.from.ptr[p.from.lineOf(row) * (p.from.stride / 32 * 34) ..][0..own.len]);
                return quantize.checkBytes(.q8_0, own) catch p.bad.store(true, .release);
            }
            var at: usize = 0;
            while (at < p.cols) : (at += 256) {
                var room: [256]f32 = undefined;
                const n: usize = @min(256, p.cols - at);
                const got = p.from.part(row, at, room[0..n]);
                for (0..n / 32) |k| {
                    const x = got[k * 32 ..][0..32];
                    var top: f32 = 0;
                    for (x) |v| {
                        if (!std.math.isFinite(v)) return p.bad.store(true, .release);
                        top = @max(top, @abs(v));
                    }
                    const scale: f16 = @floatCast(top / 127);
                    if (!std.math.isFinite(scale)) return p.bad.store(true, .release);
                    const b = out[(at / 32 + k) * 34 ..][0..34];
                    std.mem.writeInt(u16, b[0..2], @bitCast(scale), .little);
                    for (b[2..], x) |*o, v| {
                        const code: i8 = if (scale == 0) 0 else @intFromFloat(std.math.clamp(@round(v / scale), -127, 127));
                        o.* = @bitCast(code);
                    }
                }
            }
        }
    };
    var bad: std.atomic.Value(bool) = .init(false);
    pool.each(rows, &Job{ .from = from, .cols = cols, .to = to, .bad = &bad });
    return !bad.load(.acquire);
}
fn packSix(pool: *Pool, from: matrix.Rows(f32), rows: usize, cols: usize, to: []u8) bool {
    const Job = struct {
        from: matrix.Rows(f32),
        cols: usize,
        to: []u8,
        bad: *std.atomic.Value(bool),
        pub fn run(p: *const @This(), row: usize) void {
            const size = p.cols / 256 * 210;
            const out = p.to[row * size ..][0..size];
            if (lies(p.from, .q6_k)) {
                @memcpy(out, p.from.ptr[p.from.lineOf(row) * (p.from.stride / 256 * 210) ..][0..size]);
                return quantize.checkBytes(.q6_k, out) catch p.bad.store(true, .release);
            }
            var x: [256]f32 = undefined;
            for (0..p.cols / 256) |k| {
                const got = p.from.part(row, k * 256, &x);
                if (p.from.kind == .real) for (&x, got) |*o, y| {
                    o.* = y;
                };
                quantize.encodeRow(.q6_k, &x, out[k * 210 ..][0..210], null, null) catch p.bad.store(true, .release);
            }
        }
    };
    var bad: std.atomic.Value(bool) = .init(false);
    pool.each(rows, &Job{ .from = from, .cols = cols, .to = to, .bad = &bad });
    return !bad.load(.acquire);
}
