//! What a card has for a drafter (dflash.sig): its weights, the keys and
//! values it keeps of each conversation, and rooms to work in. It is the card
//! with the last layers of the model, whose output matrix it uses.
//!
//! A row of what goes into the model's layers is kept while the model reads
//! (`takeHere`), and once it is whole becomes keys and values (`feed`). The
//! kernels stand in card_dflash.sig, the products are those of the model.
const std = @import("std");
const Pool = @import("task_pool").Pool;
const card = @import("card.sig");
const kernels = @import("card_kernels.sig");
const more = @import("card_dflash.sig");
const Rounds = @import("card_rounds.sig").Rounds;
const model = @import("model.sig");
const dflash = @import("dflash.sig");
const Drafter = dflash.Drafter;
const Wanted = dflash.Wanted;
const Row = @import("decoder.sig").Row;
const Args = kernels.Args;
const argsOf = card.argsOf;
const lineOf = kernels.lineOf;

/// Rows of one pass that guesses: as many as a block of a product takes.
pub const most_rows = 512;

const whole = @backingInt(kernels.Store.f32);
const brains = @backingInt(kernels.Store.bf16);

const Weight = struct {
    at: u64 = 0,
    kind: kernels.Kind = .f16,
    in: usize = 0,
    out: usize = 0,
    /// As `card.Held.even`.
    even: bool = false,

    fn line(w: *const Weight) usize {
        return kernels.lineBytes(w.kind, w.in);
    }
};
/// As `dflash.Layer`, on the card.
const Layer = struct {
    q: Weight = .{},
    k: Weight = .{},
    v: Weight = .{},
    o: Weight = .{},
    gate: Weight = .{},
    up: Weight = .{},
    down: Weight = .{},
    attention_change: Weight = .{},
    forward_change: Weight = .{},
    attention_norm: u64 = 0,
    forward_norm: u64 = 0,
    q_norm: u64 = 0,
    k_norm: u64 = 0,
    attention_base: u64 = 0,
    forward_base: u64 = 0,
    /// Slot, keys then values, group, place: halves.
    memory: u64 = 0,
};

pub const Place = struct {
    part: *card.Part = undefined,
    module: ?*anyopaque = null,
    each: [std.enums.values(more.Kernel).len]?*anyopaque = undefined,
    team: [std.enums.values(more.Team).len]?*anyopaque = undefined,
    memory: u64 = 0,
    used: u64 = 0,
    /// Rows of the model's longest pass.
    batch: usize = 0,

    layers: [dflash.most_layers]Layer = undefined,
    join: Weight = .{},
    hidden: Weight = .{},
    join_norm: u64 = 0,
    norm: u64 = 0,

    joined: u64 = 0,
    x: u64 = 0,
    /// Lines of the word that stands for one that is not known.
    blanks: u64 = 0,
    fresh: u64 = 0,
    normed: u64 = 0,
    turned: u64 = 0,
    change: u64 = 0,
    q: u64 = 0,
    k: u64 = 0,
    v: u64 = 0,
    heads: u64 = 0,
    mixed: u64 = 0,
    gate: u64 = 0,
    up: u64 = 0,
    bent: u64 = 0,
    turns: u64 = 0,
    /// Slot and place of each row, and what each answer sees first.
    rows: u64 = 0,
    firsts: u64 = 0,
    ids: u64 = 0,
    values: u64 = 0,
    codes: u64 = 0,

    /// Whether the kernels can run it.
    pub fn knows(x: *const Drafter) bool {
        const n = &x.net;
        return n.width % 64 == 0 and n.head % 32 == 0 and n.head <= more.most_head and n.block <= more.most_block and x.m.vocabulary % 4 == 0 and n.tops <= more.tops;
    }
    /// Bytes that it takes when the model reads so many rows at once.
    pub fn bytesFor(x: *const Drafter, rows: usize) u64 {
        var p: Place = .{ .batch = rows };
        p.settle(x);
        return p.used;
    }
    fn hold(p: *Place, bytes: u64) u64 {
        defer p.used += std.mem.alignForward(u64, bytes, 256);
        return p.memory + p.used;
    }
    fn weigh(p: *Place, w: *const model.Matrix) Weight {
        var to: Weight = .{ .kind = card.kindOf(w.type), .in = w.in, .out = w.out };
        to.at = p.hold(w.out * to.line());
        return to;
    }
    /// Gives everything its place.
    fn settle(p: *Place, x: *const Drafter) void {
        const n = &x.net;
        p.used = 0;
        p.join = p.weigh(&n.join);
        p.hidden = p.weigh(&n.hidden);
        p.join_norm = p.hold(4 * n.join_norm.len);
        p.norm = p.hold(4 * n.norm.len);
        for (n.layers, p.layers[0..n.layers.len]) |*from, *to| {
            inline for (@typeInfo(dflash.Layer).@"struct".field_names) |name| {
                const w = &@field(from, name);
                @field(to, name) = if (@TypeOf(w) == *const model.Matrix) p.weigh(w) else p.hold(4 * w.len);
            }
            to.memory = p.hold(x.slot_count * x.slotBytes());
        }
        const all = @max(p.batch, most_rows);
        const heads = n.heads * n.head;
        const groups = lineOf(n.groups * n.head);
        const list = .{
            .{ &p.joined, 2 * p.batch * lineOf(n.join.in) },
            .{ &p.fresh, 4 * all * n.width },
            .{ &p.normed, 2 * all * n.width },
            .{ &p.k, 4 * all * groups },
            .{ &p.v, 4 * all * groups },
            .{ &p.turns, 8 * all * n.head / 2 },
            .{ &p.rows, 8 * all },
            .{ &p.x, 4 * most_rows * n.width },
            .{ &p.blanks, 4 * most_rows * n.width },
            .{ &p.turned, 2 * most_rows * n.width },
            .{ &p.change, 4 * most_rows * lineOf(n.changes()) },
            .{ &p.q, 4 * most_rows * lineOf(heads) },
            .{ &p.heads, 2 * most_rows * heads },
            .{ &p.mixed, 2 * most_rows * lineOf(heads) },
            .{ &p.gate, 4 * most_rows * lineOf(n.inner) },
            .{ &p.up, 4 * most_rows * lineOf(n.inner) },
            .{ &p.bent, 2 * most_rows * lineOf(n.inner) },
            .{ &p.firsts, 4 * most_rows },
            .{ &p.ids, 4 * most_rows * more.tops },
            .{ &p.values, 4 * most_rows * more.tops },
            .{ &p.codes, 4 * most_rows * lineOf(n.rank) },
        };
        inline for (list) |one| one[0].* = p.hold(one[1]);
    }

    /// Takes the memory and the kernels; the weights come with `load`.
    pub fn open(p: *Place, x: *const Drafter, part: *card.Part) card.Error!void {
        p.* = .{ .part = part, .batch = part.batch };
        const c = &part.card;
        const d = &c.driver;
        try c.here();
        errdefer p.close();
        try c.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&p.module, @embedFile("card_dflash.ptx"), 0, &.{}, &.{}));
        inline for (comptime std.enums.values(more.Kernel), &p.each) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, p.module, "decoder_" ++ @tagName(k)));
        inline for (comptime std.enums.values(more.Team), &p.team) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, p.module, "decoder_" ++ @tagName(k)));
        p.settle(x);
        const bytes = p.used;
        var memory: u64 = 0;
        try c.check("cuMemAlloc", d.cuMemAlloc_v2(&memory, bytes));
        p.memory = memory;
        p.settle(x);
        try c.check("cuMemsetD8", d.cuMemsetD8_v2(p.memory, 0, bytes));
    }
    /// Before the card itself is closed.
    pub fn close(p: *Place) void {
        const c = &p.part.card;
        if (c.context == null) return;
        const d = &c.driver;
        if (d.cuCtxSetCurrent(c.context) != 0) return;
        if (p.memory != 0) _ = d.cuMemFree_v2(p.memory);
        if (p.module) |m| _ = d.cuModuleUnload(m);
        p.memory = 0;
        p.module = null;
    }
    /// `room`: `card.Part.staging` bytes.
    pub fn load(p: *Place, x: *const Drafter, pool: *Pool, room: []u8) card.Error!void {
        const n = &x.net;
        try p.part.card.here();
        try p.bring(&p.join, &n.join, pool, room);
        try p.bring(&p.hidden, &n.hidden, pool, room);
        try p.part.card.put(p.join_norm, std.mem.sliceAsBytes(n.join_norm));
        try p.part.card.put(p.norm, std.mem.sliceAsBytes(n.norm));
        var blank: [@import("rows.sig").most_in]f32 = undefined;
        x.word(n.blank, blank[0..n.width]);
        for (0..most_rows) |i| try p.part.card.put(p.blanks + 4 * i * n.width, std.mem.sliceAsBytes(blank[0..n.width]));
        for (n.layers, p.layers[0..n.layers.len]) |*from, *to| inline for (@typeInfo(dflash.Layer).@"struct".field_names) |name| {
            const w = &@field(from, name);
            if (@TypeOf(w) == *const model.Matrix) try p.bring(&@field(to, name), w, pool, room) else try p.part.card.put(@field(to, name), std.mem.sliceAsBytes(w.*));
        };
    }
    fn bring(p: *Place, to: *Weight, from: *const model.Matrix, pool: *Pool, room: []u8) card.Error!void {
        const all: card.Woven.Rows = .{ .bytes = from.bytes, .line = from.rowBytes() };
        if (p.part.rounds.on() and to.kind == .q4_k and card.Woven.fits(all, to.in, to.out, pool)) {
            to.even = true;
            const some = card.Woven.rowsAt(to.in, room.len);
            var at: usize = 0;
            while (at < to.out) : (at += some) try p.part.card.put(to.at + card.Woven.bytes(to.in, at), card.Woven.lay(all, to.in, at, @min(some, to.out - at), pool, room));
            return;
        }
        const line = to.line();
        const rows = @max(1, room.len / line);
        var i: usize = 0;
        while (i < to.out) : (i += rows) {
            const some = @min(rows, to.out - i);
            const lay: Lay = .{ .from = from, .kind = to.kind, .first = i, .count = some, .line = line, .to = room };
            pool.each((some + Lay.step - 1) / Lay.step, &lay);
            try p.part.card.put(to.at + i * line, room[0 .. some * line]);
        }
    }
    const Lay = struct {
        const step = 16;
        from: *const model.Matrix,
        kind: kernels.Kind,
        first: usize,
        count: usize,
        line: usize,
        to: []u8,

        pub fn run(l: *const Lay, part: usize) void {
            for (part * step..@min(l.count, (part + 1) * step)) |i| card.layRow(l.kind, l.from.type, l.from.row(l.first + i), l.from.in, l.to[i * l.line ..][0..l.line]);
        }
    };

    fn forEach(p: *Place, which: more.Kernel, items: usize, a: Args) card.Error!void {
        try p.part.card.launch(@tagName(which), p.each[@backingInt(which)], (items + kernels.block - 1) / kernels.block, kernels.block, items, a);
    }
    fn asTeam(p: *Place, comptime which: more.Team, a: Args) card.Error!void {
        try p.part.card.launch(@tagName(which), p.team[@backingInt(which)], @field(more.teams, @tagName(which)).blocks(a), if (@hasDecl(@field(more.teams, @tagName(which)), "crew")) @field(more.teams, @tagName(which)).crew else kernels.threads, 0, a);
    }
    /// The products of `count` rows (bf16) with a matrix, as f32.
    fn times(p: *Place, w: *const Weight, from: u64, from_line: usize, count: usize, to: u64, to_line: usize) card.Error!void {
        const a = argsOf(.{ w.at, from, 0, to }, .{ w.in, w.out, count, w.line(), from_line, to_line }, 0);
        const c = &p.part.card;
        if (w.even) return p.part.rounds.products(c, w.kind, from, from_line, count, &.{.{ .w = w.at, .line = w.line(), .in = w.in, .out = w.out, .bias = 0, .to = to, .to_line = to_line, .even = true }});
        // An engine for many users has products for few rows as well.
        if (comptime @hasField(card.Part, "rounds")) {
            if (p.part.rounds.on()) return p.part.rounds.product(c, w.kind, a);
        }
        try c.team(switch (w.kind) {
            inline else => |kind| @field(kernels.Team, "product_" ++ @tagName(kind)),
        }, a);
    }
    const One = struct { *const Weight, u64, usize };
    /// The same with several that take the same rows, in one go where that can
    /// be.
    fn several(p: *Place, from: u64, from_line: usize, count: usize, some: []const One) card.Error!void {
        var jobs: [3]Rounds.Job = undefined;
        for (some, jobs[0..some.len]) |x, *to| {
            const w = x[0];
            if (!w.even) break;
            to.* = .{ .w = w.at, .line = w.line(), .in = w.in, .out = w.out, .bias = 0, .to = x[1], .to_line = x[2], .even = true };
        } else return p.part.rounds.products(&p.part.card, .q4_k, from, from_line, count, jobs[0..some.len]);
        for (some) |x| try p.times(x[0], from, from_line, count, x[1], x[2]);
    }
    /// Rows through a norm, for products.
    fn normTo(p: *Place, from: u64, gain: u64, to: u64, count: usize, eps: f32) card.Error!void {
        const width = p.join.out;
        try p.part.card.team(.norm, argsOf(.{ from, gain, to }, .{ width, count, 1, width, width, brains }, eps));
    }
    /// The same for each head of the questions or keys, in their place.
    fn normHeads(p: *Place, at: u64, gain: u64, head: usize, heads: usize, count: usize, eps: f32) card.Error!void {
        const line = lineOf(head * heads);
        try p.part.card.team(.norm, argsOf(.{ at, gain, at }, .{ head, count * heads, heads, line, line, whole }, eps));
    }
    /// Keys and values of `count` rows go to where the rows' places are.
    fn keep(p: *Place, x: *const Drafter, l: *const Layer, count: usize) card.Error!void {
        const n = &x.net;
        const values = l.memory + n.groups * x.groupBytes();
        try p.normHeads(p.k, l.k_norm, n.head, n.groups, count, n.eps);
        try p.part.rounds.turn(&p.part.card, count * n.groups * n.head / 2, argsOf(.{ p.k, l.memory, p.turns, p.v, values, p.rows }, .{ n.head, n.groups, lineOf(n.groups * n.head), 0, x.places, 2 * n.groups, n.head, n.head / 2 }, 0));
    }

    /// Before the first kernel of a pass of the model: the rows it will have.
    pub fn begin(p: *Place, x: *Drafter, rows: []const Row) card.Error!void {
        const c = &p.part.card;
        const width = x.net.width;
        try c.put(p.rows, std.mem.sliceAsBytes(rows));
        try c.put(p.turns, std.mem.sliceAsBytes(x.turns[0 .. rows.len * x.net.head / 2]));
        // What layers elsewhere were given.
        for (x.brought[0..x.net.taps.len], 0..) |*here, tap| if (here.*) {
            here.* = false;
            for (0..rows.len) |i| @memcpy(x.room[i * width ..][0..width], x.away[(i * x.net.taps.len + tap) * width ..][0..width]);
            try c.put(p.fresh, std.mem.sliceAsBytes(x.room[0 .. rows.len * width]));
            try p.takeHere(tap, p.fresh, rows.len);
        };
    }
    /// What a layer of the model is given stands at `from`.
    pub fn takeHere(p: *Place, tap: usize, from: u64, count: usize) card.Error!void {
        const width = p.join.out;
        try p.forEach(.beside, count * width, argsOf(.{ from, p.joined }, .{ width, lineOf(p.join.in), tap * width }, 0));
    }
    /// All that the layers were given for the rows of `begin` becomes keys
    /// and values.
    pub fn feed(p: *Place, x: *const Drafter, count: usize) card.Error!void {
        const n = &x.net;
        const groups = lineOf(n.groups * n.head);
        try p.times(&p.join, p.joined, lineOf(n.join.in), count, p.fresh, n.width);
        try p.normTo(p.fresh, p.join_norm, p.normed, count, n.eps);
        for (p.layers[0..n.layers.len]) |*l| {
            try p.several(p.normed, n.width, count, &.{ .{ &l.k, p.k, groups }, .{ &l.v, p.v, groups } });
            try p.keep(x, l, count);
        }
    }
    /// One pass for all of `some`. The drafter has laid out their words, rows
    /// and turns; the likeliest words and the codes come back to it, a line
    /// for each token that was asked for.
    pub fn think(p: *Place, x: *Drafter, some: []const *Wanted) card.Error!void {
        const n = &x.net;
        const c = &p.part.card;
        const count = some.len * n.block;
        const width = n.width;
        const heads = n.heads * n.head;
        const wide = lineOf(heads);
        const groups = lineOf(n.groups * n.head);
        const inner = lineOf(n.inner);
        try c.here();
        try c.check("cuMemcpyDtoD", c.driver.cuMemcpyDtoD_v2(p.x, p.blanks, 4 * count * width));
        for (0..some.len) |i| try c.put(p.x + 4 * i * n.block * width, std.mem.sliceAsBytes(x.words[i * n.block * width ..][0..width]));
        try c.put(p.rows, std.mem.sliceAsBytes(x.rows[0..count]));
        try c.put(p.turns, std.mem.sliceAsBytes(x.turns[0 .. count * n.head / 2]));
        try c.put(p.firsts, std.mem.sliceAsBytes(x.firsts[0..some.len]));
        for (p.layers[0..n.layers.len]) |*l| {
            try p.normTo(p.x, l.attention_norm, p.normed, count, n.eps);
            try p.times(&l.attention_change, p.normed, width, count, p.change, lineOf(n.changes()));
            try p.convolve(x, l.attention_base, 0, p.normed, brains, 0, p.turned, brains, count);
            try p.several(p.turned, width, count, &.{ .{ &l.q, p.q, wide }, .{ &l.k, p.k, groups }, .{ &l.v, p.v, groups } });
            try p.normHeads(p.q, l.q_norm, n.head, n.heads, count, n.eps);
            try p.part.rounds.turn(c, count * heads / 2, argsOf(.{ p.q, p.heads, p.turns }, .{ n.head, n.heads, wide, 0, count, 0, n.head, n.head / 2 }, 0));
            try p.keep(x, l, count);
            try p.asTeam(.heed, argsOf(.{ p.heads, l.memory, l.memory + n.groups * x.groupBytes(), p.mixed, p.rows, p.firsts }, .{ some.len, n.block, n.head, n.heads, n.heads / n.groups, wide, n.head, x.places, brains, n.window, 2 * n.groups }, n.scale));
            try p.times(&l.o, p.mixed, wide, count, p.fresh, width);
            try p.convolve(x, l.attention_base, 1, p.fresh, whole, p.x, p.x, whole, count);

            try p.normTo(p.x, l.forward_norm, p.normed, count, n.eps);
            try p.times(&l.forward_change, p.normed, width, count, p.change, lineOf(n.changes()));
            try p.convolve(x, l.forward_base, 0, p.normed, brains, 0, p.turned, brains, count);
            try p.several(p.turned, width, count, &.{ .{ &l.gate, p.gate, inner }, .{ &l.up, p.up, inner } });
            if (l.down.even and Rounds.holds(inner, count)) {
                // (ready for the product, without a way through the memory)
                try p.part.rounds.gate(c, p.gate, p.up, inner, count, 0, false, false);
                try p.times(&l.down, 0, inner, count, p.fresh, width);
            } else {
                try c.each(.gated, count * inner, argsOf(.{ p.gate, p.up, p.bent }, .{ brains, 0 }, 0));
                try p.times(&l.down, p.bent, inner, count, p.fresh, width);
            }
            try p.convolve(x, l.forward_base, 1, p.fresh, whole, p.x, p.x, whole, count);
        }
        // Only the tokens that are wanted, one after the other.
        var wanted: usize = 0;
        for (some, 0..) |one, i| {
            const its = one.out.len;
            try p.normTo(p.x + 4 * (i * n.block + 1) * width, p.norm, p.normed + 2 * wanted * width, its, n.eps);
            wanted += its;
        }
        try p.times(&p.hidden, p.normed, width, wanted, p.codes, lineOf(n.rank));
        const last: Weight = .{ .at = p.part.out.at, .kind = p.part.out.kind, .in = p.part.out.in, .out = p.part.out.out, .even = p.part.out.even };
        var from: usize = 0;
        while (from < wanted) : (from += p.part.lines) {
            const now = @min(p.part.lines, wanted - from);
            try p.times(&last, p.normed + 2 * from * width, width, now, p.part.scores, last.out);
            try p.asTeam(.best, argsOf(.{ p.part.scores, p.ids + 4 * from * more.tops, p.values + 4 * from * more.tops }, .{ last.out, now }, 0));
        }
        try c.fetch(std.mem.sliceAsBytes(x.ids[0 .. wanted * more.tops]), p.ids);
        try c.fetch(std.mem.sliceAsBytes(x.values[0 .. wanted * more.tops]), p.values);
        try c.fetch(std.mem.sliceAsBytes(x.codes[0 .. wanted * lineOf(n.rank)]), p.codes);
    }
    fn convolve(p: *Place, x: *const Drafter, base: u64, side: usize, z: u64, z_kind: u32, add: u64, to: u64, kind: u32, count: usize) card.Error!void {
        const n = &x.net;
        try p.forEach(.convolve, count * n.width, argsOf(.{ z, p.change, base, add, to }, .{ n.width, n.block, side, n.reach, n.cluster, lineOf(n.changes()), z_kind, kind }, 0));
    }
    /// What is kept of one conversation becomes another's as well.
    pub fn copy(p: *Place, x: *const Drafter, from: usize, to: usize) card.Error!void {
        const c = &p.part.card;
        const bytes = x.slotBytes();
        try c.here();
        for (p.layers[0..x.net.layers.len]) |*l| try c.check("cuMemcpyDtoD", c.driver.cuMemcpyDtoD_v2(l.memory + to * bytes, l.memory + from * bytes, bytes));
    }
};
