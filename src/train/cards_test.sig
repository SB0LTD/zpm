//! A model on several cards against the same model on one: what it has learned
//! after some steps, number by number. The cards are pieces of one device,
//! which the processor plays here; tools/train_card_check.sig takes real ones,
//! or opens one card several times.
const std = @import("std");
const answers = @import("answers.sig");
const card = @import("card.sig");
const card_model = @import("card_model.sig");
const cards = @import("cards.sig");
const card_test = @import("card_test.sig");
const model = @import("model.sig");
const model_test = @import("model_test.sig");
const optimizer = @import("optimizer.sig");
const random = @import("random.sig");

const Bench = card_test.Bench;
const Layout = cards.Layout;
const Case = model_test.Case;

/// Lines of a step at most, their length, and steps.
const most_lines = 6;
const long = 20;
const steps = 3;
const segments = [2]model.Segment{ .{ .start = 0, .end = 11 }, .{ .start = 11, .end = long } };

const Way = struct {
    layout: Layout = .{},
    table: bool = false,
    states: optimizer.Kind = .eight,
    states_away: bool = false,
    /// Lines of a step.
    lines: usize = 2,
    /// Bytes that each card has, for who gets how many layers.
    rooms: [cards.most]u64 = @splat(1 << 40),
    /// It gives vectors, and learns from pulls on them.
    vectors: bool = false,
};
/// What is left of a run: its weights, the optimizer's memories, and its
/// losses.
const Left = struct { weights: []f32, memories: []u8, losses: [steps * most_lines]f64 = @splat(0), square: [steps]f64 = @splat(0), held: f64 = 0 };

const Own = struct {
    var made: model_test.Build(f32) = undefined;
    var engine: card_model.Engine = undefined;
    var first: card.Card = .{};
    var fleet: cards.Cards = .{};
    var tokens: [most_lines][long]u32 = undefined;
    var targets: [most_lines][long]i32 = undefined;
};

fn linesOf(step: usize, out: []model.Line) void {
    for (out, Own.tokens[0..out.len], Own.targets[0..out.len], 0..) |*line, *t, *to, i| {
        for (t, 0..) |*x, k| x.* = @intCast(random.mix(random.mix(91, step * most_lines + i), k) % 40);
        for (to, 0..) |*x, k| x.* = if (k % 4 == 0 or k == 10 or k == long - 1) -1 else @intCast(t[k + 1]);
        line.* = .{ .tokens = t, .targets = to, .segments = &segments };
    }
}
/// A piece of card `k`.
fn pieceOf(b: *Bench, k: usize, bytes: usize) !card.Device {
    const d = if (b.cards.len > 0) &b.cards[k] else &b.d;
    if (b.cards.len > 0) try d.use();
    return .{ .kind = d.kind, .base = try d.take(bytes), .size = bytes };
}
fn giveBack(b: *Bench, mark: u64) void {
    b.d.used = mark;
    for (b.cards) |*d| d.used = 0;
}
/// Makes the model, puts it on its cards and trains it.
fn learn(b: *Bench, c: Case, way: Way) !Left {
    defer giveBack(b, b.d.used);
    Own.made = .{};
    try Own.made.pool.start(3);
    defer Own.made.pool.stop();
    defer Own.made.memory.close();
    try Own.made.make(c);
    const m = &Own.made.m;
    const fleet = &Own.fleet;
    fleet.* = .{};
    const plan: card_model.Plan = .{ .most = c.most, .kept = c.kept, .dropout = c.learn.dropout > 0, .vectors = way.vectors, .states = way.states };
    if (way.layout.count() == 1) {
        fleet.alone(&Own.engine, &Own.first);
        try Own.engine.init(b.memory, m, plan);
    } else {
        fleet.begin(&Own.engine, &Own.first, way.layout);
        try fleet.share(b.memory, m, plan, way.rooms[0..way.layout.count()], way.table);
    }
    for (fleet.engines[0..fleet.count], 0..) |e, k| {
        if (way.states_away) try e.putStatesAway();
        try e.fill(try pieceOf(b, k, e.d.used), try b.memory.take(u8, e.ramBytes()));
    }
    try fleet.ready(b.memory, if (way.layout.pipeline) 2 * way.layout.layers else 1);
    defer fleet.close();
    const states = try b.memory.take(optimizer.State, m.params.len);
    var numbers: usize = 0;
    var bytes: usize = 0;
    for (states, m.params) |*s, *p| {
        s.* = try .init(way.states.of(p.inner()), b.memory, p.w.len);
        numbers += p.w.len;
        bytes += s.room.len;
    }
    try fleet.push(states);
    try fleet.renew();
    var out: Left = .{ .weights = try b.memory.take(f32, numbers), .memories = try b.memory.take(u8, bytes) };
    var lines: [most_lines]model.Line = undefined;
    var hows: [most_lines]model.Learn = undefined;
    for (0..steps) |step| {
        try fleet.forget();
        linesOf(step, lines[0..way.lines]);
        for (hows[0..way.lines], 0..) |*how, i| {
            how.* = c.learn;
            how.key = random.keyOf(5, &.{ step, i });
        }
        var i: usize = 0;
        while (i < way.lines) {
            const n: usize = @min(way.lines - i, fleet.seats());
            if (way.vectors) try pulled(b, fleet, lines[i..][0..n], hows[i..][0..n]) else try fleet.train(lines[i..][0..n], hows[i..][0..n], out.losses[step * most_lines + i ..][0..n]);
            i += n;
        }
        out.square[step] = try fleet.square();
        for (0..m.params.len) |param| try fleet.update(param, &.{ .step = step + 1, .rate = 0.02, .decay = 0.01, .beta1 = 0.9, .beta2 = 0.999, .scale = 0.3, .seed = 9 });
        try fleet.renew();
    }
    linesOf(steps, lines[0..1]);
    if (!way.vectors) out.held = try fleet.row(0).loss(&lines[0]);
    try fleet.pull(states);
    var at: usize = 0;
    var from: usize = 0;
    for (m.params, states) |*p, *s| {
        @memcpy(out.weights[at..][0..p.w.len], p.w);
        at += p.w.len;
        @memcpy(out.memories[from..][0..s.room.len], s.room);
        from += s.room.len;
    }
    return out;
}
/// The vectors of the lines, and then what a pull on each number teaches.
fn pulled(b: *Bench, fleet: *cards.Cards, lines: []const model.Line, hows: []const model.Learn) !void {
    const Job = struct {
        fleet: *cards.Cards,
        lines: []const model.Line,
        hows: []const model.Learn,
        room: []f32,
        size: usize,
        back: bool,
        pub fn run(j: *const @This(), i: usize) cards.Error!void {
            const own = j.room[i * j.size ..][0..j.size];
            if (!j.back) return j.fleet.row(i).vectors(&j.lines[i], &j.hows[i], own);
            // Towards 0, a little.
            for (own) |*x| x.* *= 0.1;
            return j.fleet.row(i).trainVectors(&j.lines[i], &j.hows[i], own);
        }
    };
    // A vector for each word that counts.
    const size = long * Own.made.m.shape.width;
    var job: Job = .{ .fleet = fleet, .lines = lines, .hows = hows, .room = try b.memory.take(f32, lines.len * size), .size = size, .back = false };
    try fleet.sideBySide(lines.len, &job);
    job.back = true;
    try fleet.learn(lines, &job);
}
/// `limit` 0: not a bit may differ.
fn compare(b: *Bench, name: []const u8, c: Case, way: Way, limit: f64) !void {
    var alone = way;
    alone.layout = .{};
    alone.table = false;
    const want = try learn(b, c, alone);
    const got = try learn(b, c, way);
    if (limit > 0) {
        try b.compare(name, got.weights, want.weights, limit);
    } else {
        const same = std.mem.eql(u8, std.mem.sliceAsBytes(got.weights), std.mem.sliceAsBytes(want.weights)) and std.mem.eql(u8, got.memories, want.memories);
        if (b.print or !same) std.debug.print("  {s}: {s}\n", .{ name, if (same) "the same bits as on one card" else "other bits than on one card WRONG" });
        // How far it is off, for who has to find out why.
        try b.compare(name, got.weights, want.weights, if (same) 1e-12 else 1e-30);
        if (!same) b.failed = true;
    }
    for ([_][]const f64{ &got.losses, &got.square, &.{got.held} }, [_][]const f64{ &want.losses, &want.square, &.{want.held} }) |mine, theirs| for (mine, theirs) |x, y| {
        if (@abs(x - y) <= @max(1e-9, 10 * limit) * @max(1, @abs(y))) continue;
        std.debug.print("  {s}: a loss or a length is {d:.6} instead of {d:.6}: WRONG\n", .{ name, x, y });
        b.failed = true;
    };
}

const small: model.Shape = model_test.base;
const tied: model.Shape = blk: {
    var s = model_test.base;
    s.tied = true;
    break :blk s;
};
const adapter: Case = .{ .shape = small, .full = false, .adapter = true, .dora = true, .learn = .{ .scale = 1, .dropout = 0.2, .noise = 0.5 } };
const full: Case = .{ .shape = small, .bias = true, .learn = .{ .scale = 1, .noise = 0.5 } };
const full_tied: Case = .{ .shape = tied, .learn = .{ .scale = 1 } };
/// Sums in another order.
const near = 2e-3;

pub fn all(b: *Bench) !void {
    // The layers of a copy on several cards.
    try compare(b, "layers on 2 cards, an adapter", adapter, .{ .layout = .{ .layers = 2 } }, 0);
    try compare(b, "layers on 3 cards, everything learns", full, .{ .layout = .{ .layers = 3 }, .states = .full }, 0);
    // The second has the room for more of them.
    try compare(b, "layers on 2 unlike cards", full, .{ .layout = .{ .layers = 2 }, .rooms = .{ 1 << 20, 1 << 30, 0, 0, 0, 0, 0, 0 } }, 0);
    try compare(b, "layers on 2 cards, one matrix for words and scores", full_tied, .{ .layout = .{ .layers = 2 } }, near);
    try compare(b, "layers on 2 cards, vectors", adapter, .{ .layout = .{ .layers = 2 }, .vectors = true }, 0);
    // Several lines under way in them.
    try compare(b, "a pipeline of 2 cards, an adapter", adapter, .{ .layout = .{ .layers = 2, .pipeline = true }, .lines = 6 }, 0);
    try compare(b, "a pipeline of 3 cards, everything learns", full, .{ .layout = .{ .layers = 3, .pipeline = true }, .lines = 5 }, 0);
    // Copies with a line each, and with more.
    try compare(b, "2 copies, an adapter", adapter, .{ .layout = .{ .copies = 2 } }, 0);
    try compare(b, "2 copies, everything learns, Muon", full, .{ .layout = .{ .copies = 2 }, .states = .muon }, 0);
    try compare(b, "3 copies, 5 lines", full, .{ .layout = .{ .copies = 3 }, .lines = 5 }, near);
    try compare(b, "2 copies, vectors", adapter, .{ .layout = .{ .copies = 2 }, .vectors = true }, 0);
    // The optimizer's memories of a parameter on one of them.
    try compare(b, "2 copies in shares", full, .{ .layout = .{ .copies = 2, .sharded = true } }, 0);
    try compare(b, "2 copies in shares, their memories in RAM", full, .{ .layout = .{ .copies = 2, .sharded = true }, .states_away = true }, 0);
    try compare(b, "3 copies in shares, Muon in 8 bits", full, .{ .layout = .{ .copies = 3, .sharded = true }, .lines = 3, .states = .muon8 }, 0);
    try compare(b, "2 copies in shares, an adapter", adapter, .{ .layout = .{ .copies = 2, .sharded = true } }, 0);
    // The rows of the word table, too.
    for ([_]optimizer.Kind{ .eight, .full, .lion }) |kind| {
        try compare(b, "2 copies in shares, with the word table", full, .{ .layout = .{ .copies = 2, .sharded = true }, .table = true, .states = kind }, 0);
        // Lion only looks at which side of 0 a sum is.
        if (kind != .lion) try compare(b, "2 copies in shares, with a table that also makes the scores", full_tied, .{ .layout = .{ .copies = 2, .sharded = true }, .table = true, .states = kind }, near);
    }
    try compare(b, "2 copies in shares, with the word table, its memories in RAM", full, .{ .layout = .{ .copies = 2, .sharded = true }, .table = true, .states_away = true }, 0);
    try compare(b, "3 copies in shares, with the word table, vectors", full, .{ .layout = .{ .copies = 3, .sharded = true }, .table = true, .vectors = true, .lines = 3 }, 0);
    // Both.
    try compare(b, "2 copies on 2 cards each", full, .{ .layout = .{ .copies = 2, .layers = 2 } }, 0);
    try compare(b, "2 copies in shares on 3 cards each", adapter, .{ .layout = .{ .copies = 2, .layers = 3, .sharded = true } }, 0);
    try compare(b, "2 pipelines of 2 cards", adapter, .{ .layout = .{ .copies = 2, .layers = 2, .pipeline = true }, .lines = 6 }, near);
    try writing(b);
}
/// Answers that are written by a model whose layers are on two cards.
fn writing(b: *Bench) !void {
    defer giveBack(b, b.d.used);
    Own.made = .{};
    try Own.made.pool.start(3);
    defer Own.made.pool.stop();
    defer Own.made.memory.close();
    try Own.made.make(.{ .shape = small, .full = false, .adapter = true });
    const m = &Own.made.m;
    try m.remember(&Own.made.memory, 24);
    const states = try b.memory.take(optimizer.State, m.params.len);
    for (states, m.params) |*s, *p| s.* = try .init(.full, b.memory, p.w.len);
    const fleet = &Own.fleet;
    fleet.* = .{};
    fleet.begin(&Own.engine, &Own.first, .{ .layers = 2 });
    try fleet.share(b.memory, m, .{ .most = 24, .dropout = false, .states = .full, .answers = .{ .rows = 4, .longest = 13, .least = 19, .most = 60 } }, &.{ 1 << 40, 1 << 40 }, false);
    for (fleet.engines[0..2], 0..) |e, k| try e.fill(try pieceOf(b, k, e.d.used), &.{});
    try fleet.ready(b.memory, 1);
    defer fleet.close();
    try fleet.push(states);
    var got: [42]u32 = undefined;
    // Where two words are almost alike 16 bits may choose the other.
    try answers.check(b.memory, &fleet.row(0), m, &got, 1);
    if (b.print) std.debug.print("  answers, with the layers on 2 cards: as on the processor\n", .{});
}

test "cards: every way to share the work learns what one card learns" {
    try card_test.played(all);
}
