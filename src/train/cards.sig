//! A language model that learns on several cards.
//!
//! The cards stand in copies and layers: each copy of the model learns lines of
//! its own, and in a copy each card has a run of the layers, whose numbers go
//! from card to card by way of the computer's memory. After the lines of a
//! step the gradients of the copies are added up there, in the order of the
//! lines, and all learn the same. Copies in shares do not each keep the
//! optimizer's memories: a parameter's lie on one copy, which learns for all
//! and sends the others its weights. Then the rows of the word table can be
//! shared out as well.
//!
//! What is learned is what one card learns. Layers on several cards give the
//! same bits. Sums over copies are made in another order when a copy has more
//! than one line of a step, so that their last bits may differ.
//!
//! A card that is named twice counts as two that share its memory, and a
//! device that the processor plays can be there many times; the tests use both.
const std = @import("std");
const worker = @import("worker_thread");
const Pool = @import("task_pool").Pool;
const card = @import("card.sig");
const card_model = @import("card_model.sig");
const kernels = @import("card_kernels.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const Memory = @import("memory.sig").Memory;

const Engine = card_model.Engine;
const Host = model.Model(f32);
pub const Error = card_model.Error;
pub const most = 8;
/// Numbers of a gradient that are added up at a time.
const chunk = 4 << 20;

/// How the work is shared out.
pub const Layout = struct {
    /// Copies of the model, each with lines of its own.
    copies: usize = 1,
    /// Cards that share the layers of a copy.
    layers: usize = 1,
    /// The optimizer's memories are shared out among the copies.
    sharded: bool = false,
    /// Several lines are under way in the layers of a copy at the same time.
    pipeline: bool = false,

    pub const example = "copies=2, layers=2";
    pub const Mode = enum { layers, copies, sharded, pipeline };

    pub fn count(l: *const Layout) usize {
        return l.copies * l.layers;
    }
    /// All of `cards` in one way.
    pub fn of(mode: Mode, cards: usize) Layout {
        return switch (mode) {
            .layers => .{ .layers = cards },
            .copies => .{ .copies = cards },
            .sharded => .{ .copies = cards, .sharded = true },
            .pipeline => .{ .layers = cards, .pipeline = true },
        };
    }
    /// "copies=2, layers=2": names from `Mode`, each with its number of cards.
    /// Null when it cannot be, with the reason in `why`.
    pub fn read(text: []const u8, why: *[]const u8) ?Layout {
        var l: Layout = .{};
        var seen: [2]bool = @splat(false);
        var parts = std.mem.tokenizeAny(u8, text, ",; \t\r\n");
        while (parts.next()) |part| {
            const cut = std.mem.indexOfScalar(u8, part, '=') orelse {
                why.* = "Write each part of the layout as a name, = and a number of cards, for example copies=2, layers=2";
                return null;
            };
            const name = part[0..cut];
            const mode = std.meta.stringToEnum(Mode, name) orelse {
                const later = for ([_][]const u8{ "tensor", "context", "experts" }) |x| {
                    if (std.mem.eql(u8, x, name)) break true;
                } else false;
                why.* = if (later) "Tensors, context and experts cannot be shared out while a model learns. A layout has copies or sharded, and layers or pipeline, for example copies=2, layers=2" else "A layout has copies or sharded, and layers or pipeline, for example copies=2, layers=2";
                return null;
            };
            const n = std.fmt.parseInt(u8, part[cut + 1 ..], 10) catch 0;
            if (n < 1 or n > most) {
                why.* = "Each part of a layout has 1 to 8 cards, for example copies=2, layers=2";
                return null;
            }
            const axis: usize = @intFromBool(mode == .layers or mode == .pipeline);
            if (seen[axis]) {
                why.* = if (axis == 0) "A layout has copies or sharded, and only once, for example sharded=2, layers=2" else "A layout has layers or pipeline, and only once, for example copies=2, pipeline=2";
                return null;
            }
            seen[axis] = true;
            if (axis == 0) l.copies = n else l.layers = n;
            if (mode == .sharded) l.sharded = true;
            if (mode == .pipeline) l.pipeline = true;
        }
        if (!seen[0] and !seen[1]) {
            why.* = "The layout is empty. Write how the cards share the work, for example copies=2, layers=2";
            return null;
        }
        if (l.count() > most) {
            why.* = "A layout has 8 cards at most: its numbers are multiplied, so copies=2, layers=2 takes 4";
            return null;
        }
        return l;
    }
    pub fn format(l: Layout, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const copies = l.copies > 1 or l.layers == 1;
        if (copies) try w.print("{s}={d}", .{ if (l.sharded) "sharded" else "copies", l.copies });
        if (l.layers > 1) try w.print("{s}{s}={d}", .{ if (copies) ", " else "", if (l.pipeline) "pipeline" else "layers", l.layers });
    }
};

/// How `layers` layers are shared out by weight: those of part i go from
/// `out[i]` up to `out[i + 1]`, and each has one at least.
pub fn divide(layers: usize, weights: []const f64, out: *[most + 1]usize) void {
    const n = weights.len;
    std.debug.assert(layers >= n);
    var all: f64 = 0;
    for (weights) |x| all += x;
    var sum: f64 = 0;
    out[0] = 0;
    for (weights, 0..) |x, i| {
        sum += x;
        const goal: usize = if (all > 0) @intFromFloat(@round(@as(f64, @floatFromInt(layers)) * sum / all)) else 0;
        out[i + 1] = std.math.clamp(goal, out[i] + 1, layers - (n - 1 - i));
    }
}
/// Which rows of a table copy `which` of `copies` has: the first and how many.
/// Its numbers begin at a multiple of 256, as the optimizer takes them.
pub fn rowsOf(vocab: usize, width: usize, copies: usize, which: usize) [2]usize {
    const step = optimizer.block / std.math.gcd(width, optimizer.block);
    // Shared out in such pieces, so that a small table leaves nobody without.
    const pieces = (vocab + step - 1) / step;
    const from = pieces * which / copies * step;
    const end = if (which + 1 == copies) vocab else pieces * (which + 1) / copies * step;
    return .{ from, end - from };
}

/// A copy of the model on its cards. It gives what an `Engine` gives.
pub const Row = struct {
    engines: []const *Engine,
    /// What goes from card to card.
    handed: []f32 = &.{},
    /// Where the pull on the words is kept, when their table is cut.
    words_pull: []f32 = &.{},
    /// There are other cards, for which this thread may have worked.
    several: bool = false,
    /// How many tokens of answers can be remembered.
    places: usize = 0,

    fn at(r: *const Row, stage: usize) Error!*Engine {
        const e = r.engines[stage];
        if (r.several) try e.d.use();
        return e;
    }
    fn climb(r: *const Row, line: *const model.Line, learn: ?*const model.Learn, keeps: bool) Error!*Engine {
        for (r.engines, 0..) |_, s| {
            const e = try r.at(s);
            if (s > 0) e.given_rows = r.handed;
            try e.climb(line, learn, keeps);
            if (s + 1 == r.engines.len) return e;
            try e.giveOutput(line, r.handed);
        }
        unreachable;
    }
    fn descend(r: *const Row, line: *const model.Line, how: *const model.Learn) Error!void {
        var s = r.engines.len;
        while (s > 0) {
            s -= 1;
            const e = try r.at(s);
            try e.descend(line, how, if (s + 1 < r.engines.len) r.handed else null);
            if (s > 0) try e.givePull(line, r.handed) else if (r.words_pull.len > 0) try e.givePull(line, r.words_pull);
        }
    }
    pub fn train(r: *const Row, line: *const model.Line, how: *const model.Learn) Error!f64 {
        const total = try (try r.climb(line, how, true)).lossOf(line, how);
        try r.descend(line, how);
        return total;
    }
    pub fn loss(r: *const Row, line: *const model.Line) Error!f64 {
        return (try r.climb(line, null, false)).lossOf(line, null);
    }
    pub fn vectors(r: *const Row, line: *const model.Line, learn: ?*const model.Learn, out: []f32) Error!void {
        try (try r.climb(line, learn, false)).giveVectors(line, out);
    }
    pub fn trainVectors(r: *const Row, line: *const model.Line, how: *const model.Learn, pulls: []const f32) Error!void {
        try (try r.climb(line, how, true)).takePulls(line, pulls);
        try r.descend(line, how);
    }
    pub fn trainRead(r: *const Row, line: *const model.Line, how: *const model.Learn, by: *const model.Reader(f32)) Error!void {
        try (try r.climb(line, how, true)).letRead(line, by);
        try r.descend(line, how);
    }
    pub fn pass(r: *const Row, line: *const model.Line) Error!void {
        _ = try r.climb(line, null, false);
    }
    /// As the engine's; the layers are counted over all cards.
    pub fn passTaps(r: *const Row, line: *const model.Line, taps: *const model.Taps(f32)) Error!void {
        for (r.engines, 0..) |_, s| {
            const e = try r.at(s);
            if (s > 0) e.given_rows = r.handed;
            try e.passTaps(line, taps);
            if (s + 1 < r.engines.len) try e.giveOutput(line, r.handed);
        }
    }
    pub fn read(r: *const Row, line: *const model.Line, recall: *const model.Recall) Error!void {
        for (r.engines, 0..) |_, s| {
            const e = try r.at(s);
            if (s > 0) e.given_rows = r.handed;
            try e.read(line, recall);
            if (s + 1 < r.engines.len) try e.giveOutput(line, r.handed);
        }
    }
    pub fn draw(r: *const Row, tokens: []const u32, keys: []const u64, sharp: f64, words: usize, out: []u32) Error!void {
        try (try r.at(r.engines.len - 1)).draw(tokens, keys, sharp, words, out);
    }
    /// The losses of the words of the last line.
    pub fn losses(r: *const Row) []const f32 {
        return r.engines[r.engines.len - 1].words;
    }
    pub fn setWith(r: *const Row, with: model.With) void {
        for (r.engines) |e| e.with = with;
    }
    pub fn setPlainly(r: *const Row, plainly: bool) void {
        for (r.engines) |e| e.plainly = plainly;
    }
};

extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
/// The number of this thread; never 0.
fn thisThread() u32 {
    if (comptime @import("builtin").os.tag != .macos) return GetCurrentThreadId();
    var n: u64 = 0;
    _ = std.c.pthread_threadid_np(null, &n);
    return @truncate(n);
}

pub const Cards = struct {
    layout: Layout = .{},
    /// 1: the run's own card alone.
    count: usize = 0,
    /// Copy after copy, in each the layers in their order.
    engines: [most]*Engine = undefined,
    cards: [most]*card.Card = undefined,
    others: [most - 1]Other = @splat(.{}),
    /// Each card's idea of the model, with its own layers only.
    models: [most]Host = undefined,
    /// Lines that a copy has under way.
    depth: usize = 1,
    pool: *Pool = undefined,
    /// A thread for each card. Without them the cards work one after the other.
    hands: Pool = .{},
    main: u32 = 0,
    halt: std.atomic.Value(bool) = .init(false),
    stop: @FieldType(Host, "stop") = null,
    results: [most]?Error = @splat(null),
    /// The rows of the word table are shared out.
    cut: bool = false,
    /// The weights that others learned are not everywhere yet; the table as
    /// the products read it is not that of now.
    learned: bool = false,
    stale: bool = false,
    guests: [most][]bool = @splat(&.{}),
    rooms: [most][]f32 = @splat(&.{}),
    handed: [most][]f32 = @splat(&.{}),
    pulls: [most][]f32 = @splat(&.{}),
    table16: []u16 = &.{},
    marks: [2][]bool = @splat(&.{}),
    // Of a pipeline: the numbers between two cards for each line, and how many
    // lines each card has sent up and down.
    ups: [][]f32 = &.{},
    downs: [][]f32 = &.{},
    up: [most]std.atomic.Value(u32) = @splat(.init(0)),
    down: [most]std.atomic.Value(u32) = @splat(.init(0)),
    tick: std.atomic.Value(u32) = .init(0),

    const Other = struct { card: @import("card.sig").Card = .{}, engine: Engine = undefined, gauge: ?@import("card.sig").Gauge = null };

    /// The run has one card, and the engine is ready or will be.
    pub fn alone(c: *Cards, engine: *Engine, own: *card.Card) void {
        c.layout = .{};
        c.count = 1;
        c.cut = false;
        c.depth = 1;
        c.engines[0] = engine;
        c.cards[0] = own;
    }
    /// The first is the run's own, the others are here. Nothing is opened.
    pub fn begin(c: *Cards, engine: *Engine, own: *card.Card, layout: Layout) void {
        c.alone(engine, own);
        c.layout = layout;
        c.count = layout.count();
        for (c.engines[1..c.count], c.cards[1..c.count], c.others[0 .. c.count - 1]) |*e, *k, *o| {
            e.* = &o.engine;
            k.* = &o.card;
        }
    }
    /// Shares out the model: a counted engine for each card, whose size is then
    /// known. `rooms`: bytes for each. `cut`: with the rows of the table.
    pub fn share(c: *Cards, memory: *Memory, m: *Host, plan: card_model.Plan, rooms: []const u64, cut: bool) Error!void {
        const l = &c.layout;
        const all = m.layers;
        c.cut = cut;
        c.pool = m.pool;
        c.stop = m.stop;
        if (l.sharded and l.copies > 1) {
            for (c.guests[0..l.copies]) |*g| {
                g.* = try memory.take(bool, m.params.len);
                @memset(g.*, true);
            }
            var loads: [most]u64 = @splat(0);
            for (m.params, 0..) |*p, i| {
                if (cut and i == m.table.param) continue;
                const least = std.mem.indexOfMin(u64, loads[0..l.copies]);
                loads[least] += optimizer.places(plan.states.of(p.inner()), p.w.len).bytes;
                c.guests[least][i] = false;
            }
        }
        for (0..c.count) |k| {
            const copy = k / l.layers;
            const stage = k % l.layers;
            c.models[k] = m.*;
            c.models[k].stop = .{ .context = c, .ask = asked };
            var own = plan;
            own.starts = stage == 0;
            own.ends = stage + 1 == l.layers;
            own.guests = c.guests[copy];
            // Only the first copy writes answers.
            if (copy > 0) own.answers = .{};
            if (cut) own.table_rows = rowsOf(m.shape.vocab, m.shape.width, l.copies, copy);
            try c.engines[k].init(memory, &c.models[k], own);
        }
        if (l.layers == 1) return;
        var weights: [most]f64 = @splat(0);
        for (weights[0..l.layers], 0..) |*w, stage| {
            var least: u64 = std.math.maxInt(u64);
            for (0..l.copies) |copy| least = @min(least, rooms[copy * l.layers + stage]);
            w.* = @floatFromInt(@max(1, least >> 20));
        }
        var from: [most + 1]usize = undefined;
        divide(all.len, weights[0..l.layers], &from);
        try c.takeAll(all, &from);
        // While a card has too much and another has room, a layer moves over.
        var before = c.excess(rooms);
        for (0..2 * all.len) |_| {
            if (before.most <= 0 or before.least >= 0) return;
            const old = from;
            if (before.full < before.empty) {
                for (from[before.full + 1 .. before.empty + 1]) |*x| x.* -= 1;
            } else for (from[before.empty + 1 .. before.full + 1]) |*x| x.* += 1;
            const each_has = for (from[0..l.layers], from[1 .. l.layers + 1]) |a, b| {
                if (a >= b) break false;
            } else true;
            if (each_has) {
                try c.takeAll(all, &from);
                const now = c.excess(rooms);
                if (now.most < before.most) {
                    before = now;
                    continue;
                }
            }
            return c.takeAll(all, &old);
        }
    }
    fn takeAll(c: *Cards, all: @FieldType(Host, "layers"), from: *const [most + 1]usize) Error!void {
        const l = c.layout.layers;
        for (c.engines[0..c.count], 0..) |e, k| try e.takeLayers(all, from[k % l], from[k % l + 1]);
    }
    /// Which run of layers takes the most above its room, and which the least;
    /// below 0 there is room.
    const Excess = struct { most: i64, full: usize, least: i64, empty: usize };
    fn excess(c: *const Cards, rooms: []const u64) Excess {
        var x: Excess = .{ .most = std.math.minInt(i64), .full = 0, .least = std.math.maxInt(i64), .empty = 0 };
        for (0..c.layout.layers) |stage| {
            var own: i64 = std.math.minInt(i64);
            for (0..c.layout.copies) |copy| {
                const k = copy * c.layout.layers + stage;
                own = @max(own, @as(i64, @intCast(c.engines[k].d.used)) - @as(i64, @intCast(rooms[k])));
            }
            if (own > x.most) {
                x.most = own;
                x.full = stage;
            }
            if (own < x.least) {
                x.least = own;
                x.empty = stage;
            }
        }
        return x;
    }
    /// The model has changed beside its layers.
    pub fn look(c: *Cards, m: *const Host) void {
        if (c.count < 2) return;
        for (c.models[0..c.count]) |*own| {
            const old = own.*;
            own.* = m.*;
            own.layers = old.layers;
            own.shape = old.shape;
            own.stop = old.stop;
        }
    }
    /// After every engine is filled: what the cards need between them.
    /// `depth`: lines that a copy has under way in a pipeline.
    pub fn ready(c: *Cards, memory: *Memory, depth: usize) Error!void {
        if (c.count < 2) return;
        const l = &c.layout;
        const one = c.engines[0];
        const size = one.plan.most * one.m.shape.width;
        c.depth = if (l.pipeline and l.layers > 1) @max(1, depth) else 1;
        if (l.layers > 1) for (c.handed[0..l.copies]) |*x| {
            x.* = try memory.take(f32, size);
        };
        if (c.depth > 1) for ([_]*[][]f32{ &c.ups, &c.downs }) |list| {
            list.* = try memory.take([]f32, c.count * c.depth);
            for (list.*, 0..) |*x, i| {
                // The last sends nothing up, and the first nothing down.
                const stage = (i / c.depth) % l.layers;
                if (stage == if (list == &c.ups) l.layers - 1 else 0) continue;
                x.* = try memory.take(f32, size);
            }
        };
        if (c.cut and one.table16 == 0) for (c.pulls[0..l.copies]) |*x| {
            x.* = try memory.take(f32, size);
        };
        if (one.table16 != 0) c.table16 = try memory.take(u16, one.m.shape.vocab * kernels.lineOf(one.m.shape.width));
        var largest: usize = 0;
        for (c.engines[0..c.count]) |e| largest = @max(largest, e.gradient_bytes / 4);
        for (c.rooms[0..@max(2, l.copies)]) |*x| x.* = try memory.take(f32, @min(chunk, largest));
        for (&c.marks) |*x| x.* = try memory.take(bool, one.params.len);
        for (c.engines[0..c.count]) |e| if (e.d.kind != .card) return;
        c.hands.start(c.count) catch c.hands.stop();
    }
    pub fn close(c: *Cards) void {
        c.hands.stop();
        for (&c.others) |*o| {
            o.gauge = null;
            o.card.close();
        }
        if (c.count > 0) c.alone(c.engines[0], c.cards[0]);
    }

    /// Lines that can be learned at once.
    pub fn seats(c: *const Cards) usize {
        return c.layout.copies * c.depth;
    }
    pub fn row(c: *Cards, copy: usize) Row {
        const l = c.layout.layers;
        const own = c.engines[copy * l ..][0..l];
        var places: usize = std.math.maxInt(usize);
        for (own) |e| places = @min(places, e.places);
        return .{ .engines = own, .handed = c.handed[copy], .words_pull = c.pulls[copy], .several = c.count > 1, .places = places };
    }
    fn here(c: *Cards, k: usize) Error!*Engine {
        if (c.count > 1) try c.engines[k].d.use();
        return c.engines[k];
    }
    fn first(c: *Cards) Error!void {
        _ = try c.here(0);
    }
    /// What the models ask between two layers.
    fn asked(raw: *anyopaque) bool {
        const c: *Cards = @ptrCast(@alignCast(raw));
        if (c.halt.load(.acquire)) return true;
        // The studio is asked by one thread only.
        if (c.main != 0 and thisThread() != c.main) return false;
        const own = c.stop orelse return false;
        if (!own.ask(own.context)) return false;
        c.halt.store(true, .release);
        return true;
    }
    /// `job.run(k)` for each of `n` parts, side by side when there are
    /// threads. What a part does, it does on its own cards.
    fn each(c: *Cards, n: usize, job: anytype) Error!void {
        const Job = @TypeOf(job);
        const Part = struct {
            c: *Cards,
            job: Job,
            pub fn run(p: *const @This(), k: usize) void {
                p.job.run(k) catch |e| {
                    p.c.results[k] = e;
                    p.c.halt.store(true, .release);
                    p.c.moved();
                };
            }
        };
        c.main = thisThread();
        c.halt.store(false, .release);
        c.results = @splat(null);
        c.hands.each(n, &Part{ .c = c, .job = job });
        try c.told();
        try c.first();
    }
    /// What went wrong. A card that only stopped because of another says
    /// nothing.
    fn told(c: *Cards) Error!void {
        var stopped = false;
        for (c.results[0..c.count]) |result| {
            const e = result orelse continue;
            if (e == error.Stopped) {
                stopped = true;
                continue;
            }
            c.first() catch {};
            return e;
        }
        if (!stopped) return;
        try c.first();
        return error.Stopped;
    }
    fn moved(c: *Cards) void {
        _ = c.tick.fetchAdd(1, .seq_cst);
        worker.wakeAll(&c.tick);
    }
    pub fn trouble(c: *Cards) []const u8 {
        // Those that never failed have no code.
        for (c.cards[0..c.count]) |x| if (x.code != 0) return x.trouble();
        return c.cards[0].trouble();
    }
    /// The first copy has its layers on so many cards.
    pub fn stages(c: *const Cards) []const *Engine {
        return c.engines[0..c.layout.layers];
    }
    /// Layers of a copy that wait in RAM.
    pub fn away(c: *const Cards) usize {
        var n: usize = 0;
        for (c.stages()) |e| n += e.plan.away;
        return n;
    }
    /// The optimizer's memories of a parameter that wait in RAM, all of them;
    /// null when they are on a card, or in pieces.
    pub fn stateRoom(c: *Cards, param: usize) ?[]u8 {
        const e = c.engines[c.ownerOf(param) orelse return null];
        const o = &e.params[param];
        return if (e.plan.states_away and o.count == e.m.params[param].w.len) e.stateRoom(param) else null;
    }

    // ── The lines of a step ─────────────────────────────────────────────

    /// `job.run(copy)` for each copy that has one of `lines`, which it learns.
    pub fn learn(c: *Cards, lines: []const model.Line, job: anytype) Error!void {
        try c.sideBySide(lines.len, job);
        if (c.pulls[0].len == 0 or c.count < 2) return;
        // In the order of the lines, as on one card.
        for (lines, c.pulls[0..lines.len]) |*line, pull_on| for (0..c.count) |k| try (try c.here(k)).takeWords(line, pull_on);
        try c.first();
    }
    /// The same for copies that only read.
    pub fn sideBySide(c: *Cards, n: usize, job: anytype) Error!void {
        if (c.count < 2) return if (n > 0) job.run(0);
        try c.each(n, job);
    }
    /// Learns up to `seats` lines, and gives the loss of each.
    pub fn train(c: *Cards, lines: []const model.Line, hows: []const model.Learn, out: []f64) Error!void {
        if (c.depth > 1 and lines.len > 1) return c.flow(lines, hows, out);
        const Job = struct {
            c: *Cards,
            lines: []const model.Line,
            hows: []const model.Learn,
            out: []f64,
            fn run(j: *const @This(), copy: usize) Error!void {
                j.out[copy] = try j.c.row(copy).train(&j.lines[copy], &j.hows[copy]);
            }
        };
        std.debug.assert(lines.len <= c.layout.copies);
        try c.learn(lines, &Job{ .c = c, .lines = lines, .hows = hows, .out = out });
    }

    /// A pipeline. Each card first sends its lines up, then takes them back in
    /// the same order. What a line left on a card was overwritten by the next,
    /// so its way up is done again before the way down.
    const Flow = struct {
        c: *Cards,
        lines: []const model.Line,
        hows: []const model.Learn,
        out: []f64,

        /// Of the copy of card `k`: its first line, and how many it has.
        fn own(f: *const Flow, k: usize) [2]usize {
            const from: usize = @min(f.lines.len, k / f.c.layout.layers * f.c.depth);
            return .{ from, @min(f.c.depth, f.lines.len - from) };
        }
        fn isLast(f: *const Flow, k: usize) bool {
            return k % f.c.layout.layers + 1 == f.c.layout.layers;
        }
        fn total(f: *const Flow, k: usize) usize {
            const n = f.own(k)[1];
            return if (f.isLast(k)) n else 2 * n;
        }
        /// What the `i`-th piece of work of card `k` waits for is there.
        fn can(f: *const Flow, k: usize, i: usize) bool {
            const n = f.own(k)[1];
            if (i >= n) return f.c.down[k + 1].load(.acquire) > i - n;
            return k % f.c.layout.layers == 0 or f.c.up[k - 1].load(.acquire) > i;
        }
        fn do(f: *const Flow, k: usize, i: usize) Error!void {
            const c = f.c;
            const e = c.engines[k];
            const from, const n = f.own(k);
            const which = i % n;
            const line = &f.lines[from + which];
            const how = &f.hows[from + which];
            const begins = k % c.layout.layers == 0;
            const ends = f.isLast(k);
            if (!begins) e.given_rows = c.ups[(k - 1) * c.depth + which];
            const going_up = i < n;
            if (going_up or n > 1) try e.climb(line, how, ends or !going_up or n == 1);
            if (going_up and !ends) {
                try e.giveOutput(line, c.ups[k * c.depth + which]);
                _ = c.up[k].fetchAdd(1, .release);
                return c.moved();
            }
            if (ends) f.out[from + which] = try e.lossOf(line, how);
            try e.descend(line, how, if (ends) null else c.downs[(k + 1) * c.depth + which]);
            if (!begins) try e.givePull(line, c.downs[k * c.depth + which]);
            _ = c.down[k].fetchAdd(1, .release);
            c.moved();
        }
        fn run(f: *const Flow, k: usize) Error!void {
            _ = try f.c.here(k);
            for (0..f.total(k)) |i| {
                while (true) {
                    const now = f.c.tick.load(.acquire);
                    if (f.can(k, i)) break;
                    if (asked(f.c)) return error.Stopped;
                    worker.waitForChange(&f.c.tick, now, 20);
                }
                try f.do(k, i);
            }
        }
        /// The same without threads: whoever can does one piece in turn.
        fn inTurn(f: *const Flow) Error!void {
            var done: [most]usize = @splat(0);
            var any = true;
            while (any) {
                any = false;
                for (done[0..f.c.count], 0..) |*i, k| if (i.* < f.total(k) and f.can(k, i.*)) {
                    _ = try f.c.here(k);
                    try f.do(k, i.*);
                    i.* += 1;
                    any = true;
                };
            }
        }
    };
    fn flow(c: *Cards, lines: []const model.Line, hows: []const model.Learn, out: []f64) Error!void {
        for (&c.up, &c.down) |*a, *b| {
            a.store(0, .release);
            b.store(0, .release);
        }
        const f: Flow = .{ .c = c, .lines = lines, .hows = hows, .out = out };
        if (c.hands.helpers + 1 == c.count) return c.each(c.count, &f);
        c.halt.store(false, .release);
        c.main = thisThread();
        try f.inTurn();
        try c.first();
    }

    // ── What is learned from them ───────────────────────────────────────

    pub fn forget(c: *Cards) Error!void {
        for (0..c.count) |k| try (try c.here(k)).forget();
        try c.first();
    }
    pub fn still(c: *Cards, param: usize) Error!void {
        for (0..c.count) |k| try (try c.here(k)).still(param);
        try c.first();
    }
    const Move = struct {
        c: *Cards,
        stage: usize,
        at: usize,
        n: usize,
        way: enum { get, put },
        fn run(j: *const Move, k: usize) Error!void {
            const e = try j.c.here(k * j.c.layout.layers + j.stage);
            const place = e.gradients + j.at * 4;
            switch (j.way) {
                .get => try e.d.get(std.mem.sliceAsBytes(j.c.rooms[k][0..j.n]), place),
                .put => try e.d.put(place, std.mem.sliceAsBytes(j.c.rooms[0][0..j.n])),
            }
        }
    };
    const Add = struct {
        to: []f32,
        x: []const f32,
        const part = 1 << 16;
        pub fn run(a: *const Add, i: usize) void {
            const end: usize = @min(a.to.len, (i + 1) * part);
            for (a.to[i * part .. end], a.x[i * part .. end]) |*o, v| o.* += v;
        }
    };
    fn add(c: *Cards, to: []f32, x: []const f32) void {
        c.pool.each((to.len + Add.part - 1) / Add.part, &Add{ .to = to, .x = x });
    }
    /// The gradients of all lines come together, and every card has their sum.
    fn meet(c: *Cards) Error!void {
        const l = &c.layout;
        for (0..l.layers) |stage| try (try c.here(stage)).gather();
        if (l.copies > 1) for (0..l.layers) |stage| {
            const all: usize = @intCast(c.engines[stage].alike_bytes / 4);
            var at: usize = 0;
            while (at < all) : (at += c.rooms[0].len) {
                const n: usize = @min(c.rooms[0].len, all - at);
                try c.each(l.copies, &Move{ .c = c, .stage = stage, .at = at, .n = n, .way = .get });
                for (c.rooms[1..l.copies]) |x| c.add(c.rooms[0][0..n], x[0..n]);
                try c.each(l.copies, &Move{ .c = c, .stage = stage, .at = at, .n = n, .way = .put });
            }
        };
        if (l.layers > 1) try c.meetTable();
        try c.first();
    }
    /// A word table that learns and is the last matrix as well is on the first
    /// and on the last card of a copy.
    fn meetTable(c: *Cards) Error!void {
        const table = switch (c.models[0].table) {
            .param => |p| p,
            else => return,
        };
        const last = c.layout.layers - 1;
        if (c.engines[last].params[table].elsewhere) return;
        const all = c.models[0].params[table].w.len;
        var at: usize = 0;
        while (at < all) : (at += c.rooms[0].len) {
            const n: usize = @min(c.rooms[0].len, all - at);
            const sum = c.rooms[0][0..n];
            const more = c.rooms[1][0..n];
            for ([_]usize{ 0, last }, [_][]f32{ sum, more }) |k, to| {
                const e = try c.here(k);
                try e.d.get(std.mem.sliceAsBytes(to), e.params[table].g + at * 4);
            }
            c.add(sum, more);
            for (0..c.count) |k| {
                const e = try c.here(k);
                if (!e.params[table].elsewhere) try e.d.put(e.params[table].g + at * 4, std.mem.sliceAsBytes(sum));
            }
        }
    }
    /// The sum of the squares of the step's gradient. The gradients of all
    /// cards have come together then.
    pub fn square(c: *Cards) Error!f64 {
        if (c.count == 1) return c.engines[0].square();
        try c.meet();
        if (c.layout.layers == 1 and !c.cut) return c.engines[0].square();
        const which, const seen = c.marks;
        @memset(seen, false);
        var total: f64 = 0;
        for (0..c.count) |k| {
            const e = try c.here(k);
            for (e.params, which, seen, 0..) |*o, *yes, *was, i| {
                yes.* = !o.elsewhere and (!was.* or (c.cut and i == c.models[0].table.param));
                was.* = was.* or yes.*;
            }
            total += try e.squareOf(which);
        }
        try c.first();
        return total;
    }
    /// The same of one parameter; after `square`, which brings them together.
    pub fn squareOne(c: *Cards, param: usize) Error!f64 {
        if (c.count == 1) return c.engines[0].squareOne(param);
        const parted = c.cut and param == c.models[0].table.param;
        var total: f64 = 0;
        for (0..c.count) |k| {
            if (c.engines[k].params[param].elsewhere) continue;
            total += try (try c.here(k)).squareOne(param);
            if (!parted) break;
        }
        try c.first();
        return total;
    }
    /// No number of a parameter's gradient stays further from 0 than this, on
    /// any card that has it.
    pub fn clamp(c: *Cards, param: usize, top: f32) Error!void {
        if (c.count == 1) return c.engines[0].clampGradient(param, top);
        for (0..c.count) |k| if (!c.engines[k].params[param].elsewhere) try (try c.here(k)).clampGradient(param, top);
        try c.first();
    }
    pub fn update(c: *Cards, param: usize, how: *const optimizer.How) Error!void {
        if (c.count == 1) return c.engines[0].update(param, how);
        for (0..c.count) |k| if (c.engines[k].params[param].owned()) try (try c.here(k)).update(param, how);
        try c.first();
        c.learned = true;
        c.stale = true;
    }
    /// The first card that has a parameter with the optimizer's memories.
    fn ownerOf(c: *const Cards, param: usize) ?usize {
        for (c.engines[0..c.count], 0..) |e, k| if (e.params[param].owned()) return k;
        return null;
    }
    /// Between the cards' weights and the host's.
    const Weights = struct {
        c: *Cards,
        way: enum { fetch, spread, table },
        states: []const optimizer.State = &.{},
        fn run(j: *const Weights, k: usize) Error!void {
            const c = j.c;
            const e = try c.here(k);
            if (j.way == .table) return e.d.put(e.table16, std.mem.sliceAsBytes(c.table16));
            if (j.states.len > 0 and e.plan.states_away) try e.d.wait();
            for (e.params, 0..) |*o, i| {
                if (o.elsewhere) continue;
                if (j.way == .spread) {
                    if (o.guest) try e.pushWeight(i);
                    continue;
                }
                const own = c.cut and i == c.models[0].table.param;
                if (!own and c.ownerOf(i) != k) continue;
                try e.pullWeight(i);
                if (j.states.len > 0) try e.pullState(i, &j.states[i]);
            }
        }
    };
    /// The host's table as the products read it, rounded as the card does it.
    const Round = struct {
        w: []const f32,
        width: usize,
        out: []u16,
        pub fn run(r: *const Round, at: usize) void {
            const line = kernels.lineOf(r.width);
            const some = (1 << 31) / line;
            const from = r.w[at * r.width ..][0..r.width];
            for (r.out[at * line ..][0..r.width], from, 0..) |*o, x, i| o.* = kernels.spread(x, @intCast((at % some) * line + i));
        }
    };
    /// After every change of the weights: what the others learned, and DoRA's
    /// lengths.
    pub fn renew(c: *Cards) Error!void {
        if (c.count == 1) return c.engines[0].renew();
        if (c.learned and (c.layout.sharded or c.cut)) {
            try c.each(c.count, &Weights{ .c = c, .way = .fetch });
            try c.each(c.count, &Weights{ .c = c, .way = .spread });
        }
        c.learned = false;
        if (c.stale and c.table16.len > 0) {
            const m = &c.models[0];
            c.pool.each(m.shape.vocab, &Round{ .w = m.params[m.table.param].w, .width = m.shape.width, .out = c.table16 });
            try c.each(c.count, &Weights{ .c = c, .way = .table });
        }
        c.stale = false;
        for (0..c.count) |k| try (try c.here(k)).renew();
        try c.first();
    }
    pub fn keepStart(c: *Cards) Error!void {
        for (0..c.count) |k| try (try c.here(k)).keepStart();
        try c.first();
    }
    pub fn push(c: *Cards, states: []const optimizer.State) Error!void {
        for (0..c.count) |k| try (try c.here(k)).push(states);
        try c.first();
        c.learned = false;
        c.stale = true;
    }
    pub fn pull(c: *Cards, states: []const optimizer.State) Error!void {
        if (c.count == 1) return c.engines[0].pull(states);
        try c.each(c.count, &Weights{ .c = c, .way = .fetch, .states = states });
    }
    pub fn pullWeights(c: *Cards) Error!void {
        if (c.count == 1) return c.engines[0].pullWeights();
        try c.each(c.count, &Weights{ .c = c, .way = .fetch });
    }
};

test "layouts: what is written, and what it must not be" {
    const t = std.testing;
    var why: []const u8 = "";
    for ([_]struct { []const u8, Layout, []const u8 }{
        .{ "copies=2, layers=2", .{ .copies = 2, .layers = 2 }, "copies=2, layers=2" },
        .{ " sharded=4", .{ .copies = 4, .sharded = true }, "sharded=4" },
        .{ "pipeline=2;copies=3", .{ .copies = 3, .layers = 2, .pipeline = true }, "copies=3, pipeline=2" },
        .{ "layers=3", .{ .layers = 3 }, "layers=3" },
        .{ "copies=1", .{}, "copies=1" },
    }) |x| {
        const l = Layout.read(x[0], &why) orelse return error.TestUnexpectedResult;
        try t.expectEqual(x[1], l);
        var b: [60]u8 = undefined;
        try t.expectEqualStrings(x[2], try std.fmt.bufPrint(&b, "{f}", .{l}));
    }
    for ([_][]const u8{ "", " , ", "copies", "copies=", "copies=0", "copies=9", "copies=2,sharded=2", "layers=2,pipeline=2", "copies=4,layers=4", "tensor=2", "Copies=2", "copies=2=2" }) |text| {
        why = "";
        try t.expect(Layout.read(text, &why) == null);
        try t.expect(why.len > 20 and std.mem.indexOf(u8, why, "=2") != null);
    }
    try t.expect(Layout.of(.pipeline, 3).count() == 3 and Layout.of(.sharded, 2).sharded);
}
test "names of cards" {
    const t = std.testing;
    const Which = card.Card.Which;
    try t.expectEqual(@as(usize, 1), Which.read("1").?.index);
    try t.expectEqual(@as(u64, 0xf2a1), Which.read("luid:000000000000F2A1").?.luid);
    const x = Which.read("NVIDIA GeForce RTX 5090#1@luid:0a").?.named;
    try t.expect(x.nth == 1 and x.luid.? == 10);
    try t.expectEqualStrings("NVIDIA GeForce RTX 5090", x.name);
    try t.expect(Which.read("A#0").?.named.luid == null and x.budget == 0);
    const y = Which.read("A#2=1.5@luid:0a").?.named;
    try t.expect(y.nth == 2 and y.budget == 3 << 29 and y.luid.? == 10);
    for ([_][]const u8{ "", "A", "#0", "A#", "A#x", "A#0@1", "A#0@luid:", "luid:x", "A#0=", "A#0=x", "A#0=-1", "A=1#0x" }) |bad| try t.expect(Which.read(bad) == null);
}
test "layers and rows shared out" {
    const t = std.testing;
    var out: [most + 1]usize = undefined;
    divide(28, &.{ 1, 1 }, &out);
    try t.expectEqualSlices(usize, &.{ 0, 14, 28 }, out[0..3]);
    divide(10, &.{ 3, 1, 1 }, &out);
    try t.expectEqualSlices(usize, &.{ 0, 6, 8, 10 }, out[0..4]);
    // Each has one, whatever its weight.
    divide(3, &.{ 100, 1, 0 }, &out);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, out[0..4]);
    for ([_][3]usize{ .{ 40, 32, 2 }, .{ 151936, 1024, 3 }, .{ 100, 8, 4 } }) |x| {
        var next: usize = 0;
        for (0..x[2]) |i| {
            const rows = rowsOf(x[0], x[1], x[2], i);
            try t.expect(rows[0] == next and (rows[0] * x[1]) % 256 == 0 and rows[1] > 0);
            next += rows[1];
        }
        try t.expectEqual(x[0], next);
    }
}
