//! Tries the picture model's training on the graphics card:
//!
//!   train_picture_card_check tests       small models against the processor
//!   train_picture_card_check real TRANSFORMER.gguf SIDE BITS [AWAY]
//!   train_picture_card_check learn TRANSFORMER.gguf VAE TEXT_ENCODER PICTURES SIDE
//!
//! `real` compares what the model says about 128 by 128 pixels, and the
//! adapters' gradients for a pull that is given and so the same everywhere,
//! with the processor's in 32 bits: once with the file's numbers, and once
//! with those that the card has, rounded to BITS (4, 6, 8 or 16). Only the
//! second must agree: what is left there is the arithmetic. The first shows
//! what rounding the weights does. Then the card's gradient is held against
//! the card's own answers: a small walk along it must change them by as much
//! as it says. At last it learns from a made-up picture of SIDE by SIDE pixels
//! with 100 words, on attention's adapters of rank 16, and says how long a step
//! takes and what memory. AWAY blocks wait in RAM, else as few as must. The
//! same step twice must give the same numbers.
//!
//! `learn` asks what the rounding means for learning: for some pictures of the
//! folder (it has a rows.jsonl) at four levels of noise, the loss and the loss's
//! gradients with 16, 8, 6 and 4 bits, beside the size of what the model has
//! left to learn. And the same with other noise, which every step has. It
//! judges nothing but that the numbers are numbers.
//!
//! Ends with PASS or FAIL.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const card = train.card;
const print = std.debug.print;
const Model = train.model.Model(f32);
const Rows = @FieldType(Model.Linear, "weight");
const Bits = train.picture_card.Bits;
const Engine = train.picture_card.Engine;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var the_card: card.Card = .{};
    var times: card.Times = .{};
    var file: gen.weights.Gguf = .{};
    var model: Model = undefined;
    var engine: Engine = undefined;
    var words: [6][2048]u8 = undefined;
    /// The card's own numbers, for the processor.
    var second: train.memory.Memory = .{};
    var coder: train.coder.Coder = undefined;
    var prepared: train.prepare.Prepared = .{};
};
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s}; {s}; {s}\n", .{ e, S.the_card.trouble(), gen.weights.misfit, train.files.trouble });
        break :blk false;
    };
    S.the_card.close();
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn run(init: std.process.Init) !bool {
    var buffer: [16 << 10]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var given: [6][]const u8 = undefined;
    var n: usize = 0;
    while (try argv.next()) |arg| : (n += 1) {
        if (n == given.len or arg.len > 2048) return error.WrongArguments;
        @memcpy(S.words[n][0..arg.len], arg);
        given[n] = S.words[n][0..arg.len];
    }
    if (n == 0) return error.WrongArguments;
    try S.pool.start(12);
    defer S.pool.stop();
    defer S.memory.close();
    const c = &S.the_card;
    if (std.mem.eql(u8, given[0], "tests")) {
        try c.open();
        print("{s}, {d} MB free\n", .{ c.name, try c.free() >> 20 });
        var b: train.card_test.Bench = .{ .d = try c.load(128 << 20), .memory = &S.memory, .pool = &S.pool, .print = true };
        c.times = &S.times;
        try train.picture_card_test.models(&b);
        return !b.failed;
    }
    if (n == 6 and std.mem.eql(u8, given[0], "learn")) return learn(given[1], given[2], given[3], given[4], try sideOf(given[5]));
    if (n < 4 or !std.mem.eql(u8, given[0], "real")) return error.WrongArguments;
    const bits = std.meta.stringToEnum(Bits, switch (try std.fmt.parseInt(u8, given[3], 10)) {
        4 => "four",
        6 => "six",
        8 => "eight",
        16 => "sixteen",
        else => return error.WrongArguments,
    }).?;
    return real(given[1], try sideOf(given[2]) / 16, bits, if (n > 4) try std.fmt.parseInt(usize, given[4], 10) else null);
}
fn sideOf(text: []const u8) !usize {
    const side = try std.fmt.parseInt(usize, text, 10);
    return if (side % 16 != 0 or side < 128 or side > 2048) error.WrongArguments else side;
}
fn ms(from: u64) u64 {
    return (card.now() - from) / 1_000_000;
}
fn open(bytes: []const u8) !void {
    try S.file.open(bytes);
    S.model = .{ .shape = .{}, .pool = &S.pool, .scale = 1 };
    try train.load.fromGguf(&S.model, &S.memory, &S.file);
    try train.load.adapters(&S.model, &S.memory, 16, 7, .{});
}
fn itemOf(tokens: usize, words: usize) !Model.Item {
    const s = &S.model.shape;
    const x = try S.memory.take(f32, tokens * tokens * s.patch);
    const w = try S.memory.take(f32, words * s.word_width);
    for (x, 0..) |*v, i| v.* = @floatCast(train.random.unit(1, i) * 4 - 2);
    for (w, 0..) |*v, i| v.* = @floatCast(train.random.unit(2, i) * 4 - 2);
    return .{ .high = tokens, .wide = tokens, .x = x, .words = w, .time = 0.3 };
}

/// How far `got` is from `want`, in its length, and that length.
const Apart = struct {
    off: f64 = 0,
    all: f64 = 0,
    fn add(a: *Apart, got: []const f32, want: []const f32) void {
        for (got, want) |x, y| {
            a.off += (@as(f64, x) - y) * (@as(f64, x) - y);
            a.all += @as(f64, y) * y;
        }
    }
    fn share(a: Apart) f64 {
        return @sqrt(a.off / @max(a.all, 1e-60));
    }
};
/// What one side says: the answer, and all gradients.
const Says = struct {
    out: []f32,
    g: [][]f32,

    fn room(out: usize) !Says {
        const g = try S.memory.take([]f32, S.model.params.len);
        for (g, S.model.params) |*x, *p| x.* = try S.memory.take(f32, p.g.len);
        return .{ .out = try S.memory.take(f32, out), .g = g };
    }
    fn processor(s: *const Says, item: *const Model.Item, pulls: []const f32) !void {
        const from = card.now();
        for (S.model.params) |*p| @memset(p.g, 0);
        @memcpy(s.out, try S.model.see(item, &.{}));
        try S.model.learn(pulls, &.{});
        for (s.g, S.model.params) |x, *p| @memcpy(x, p.g);
        print("the processor: {d} ms there and back\n", .{ms(from)});
    }
    fn onCard(s: *const Says, item: *const Model.Item, pulls: []const f32) !void {
        try S.engine.forget();
        @memcpy(s.out, try S.engine.see(item, &.{}));
        try S.engine.learn(pulls, &.{});
        for (s.g, 0..) |x, i| try S.engine.gradient(i, x);
    }
    /// Prints how far apart two are; `limit` 0 asks for nothing.
    fn compare(s: *const Says, what: []const u8, want: *const Says, limit: f64) bool {
        var out: Apart = .{};
        out.add(s.out, want.out);
        print("{s}\n  the answer: off by {e:.1} of its length\n", .{ what, out.share() });
        var good = limit == 0 or out.share() < limit;
        for ([_][]const u8{ "A", "B" }, 0..) |name, half| {
            var sum: Apart = .{};
            var worst: f64 = 0;
            var which: usize = half;
            var i = half;
            while (i < s.g.len) : (i += 2) {
                var one: Apart = .{};
                one.add(s.g[i], want.g[i]);
                sum.off += one.off;
                sum.all += one.all;
                if (one.share() <= worst) continue;
                worst = one.share();
                which = i;
            }
            print("  gradients of {s}: length {e:.4}, off by {e:.1} of it; the worst is {s}, off by {e:.1}\n", .{ name, @sqrt(sum.all), sum.share(), S.model.params[which].name, worst });
            if (limit != 0 and !(sum.share() < 10 * limit)) good = false;
        }
        // Rounding grows from the last block to the first; a fault jumps.
        print("  by block, from the last:", .{});
        var l = S.model.blocks.len;
        while (l > 0) {
            l -= 1;
            var one: Apart = .{};
            for (&S.model.blocks[l].linear) |*x| if (x.a < s.g.len) {
                for ([_]u32{ x.a, x.b }) |i| one.add(s.g[i], want.g[i]);
            };
            if (one.all > 0) print(" {d:.3}", .{one.share()});
        }
        print("\n", .{});
        if (limit != 0) print("  limits {e:.0} and {e:.0}: {s}\n", .{ limit, 10 * limit, if (good) "right" else "WRONG" });
        return good;
    }
};
/// Gives the processor the weights as they are on the card. False: there is
/// no room, or 16 bits, which round no more than the products do.
fn asOnCard(bits: Bits, saved: [][7]Rows) !bool {
    if (bits == .sixteen) return false;
    var need: u64 = 0;
    for (S.model.blocks) |*b| for (&b.linear) |*x| {
        if (x.in % 256 != 0) return false;
        need += x.out * bits.rowBytes(x.in);
    };
    if (train.memory.free()) |free| if (free < need + (2 << 30)) {
        print("{d} MB of RAM would be needed for the card's numbers\n", .{need >> 20});
        return false;
    };
    for (S.model.blocks, saved) |*b, *s| for (&b.linear, s) |*x, *own| {
        own.* = x.weight;
        const to = try S.second.take(u8, x.out * bits.rowBytes(x.in));
        if (!train.picture_card.pack(bits, &S.pool, x.weight, x.out, x.in, to)) return error.NotANumber;
        x.weight = .{ .ptr = to.ptr, .stride = x.in, .kind = .boxed, .type = switch (bits) {
            .four => .q4_0,
            .six => .q6_k,
            else => .q8_0,
        } };
    };
    return true;
}
/// Walks a little along the card's gradient, both ways: how much of the change
/// that it says is there.
fn walk(item: *const Model.Item, pulls: []const f32, says: *const Says, states: []const train.optimizer.State) !bool {
    const m = &S.model;
    const e = &S.engine;
    var square: f64 = 0;
    for (says.g) |g| for (g) |x| {
        square += @as(f64, x) * x;
    };
    const length = @sqrt(square);
    const own = try S.memory.take([]f32, m.params.len);
    for (own, m.params) |*x, *p| {
        x.* = try S.memory.take(f32, p.w.len);
        @memcpy(x.*, p.w);
    }
    var nearest: f64 = 0;
    for ([_]f64{ 0.05, 0.1, 0.2, 0.4 }) |step| {
        var sums: [2]f64 = @splat(0);
        for (&sums, [_]f64{ step, -step }) |*sum, way| {
            for (m.params, own, says.g) |*p, w, g| for (p.w, w, g) |*o, x, d| {
                o.* = @floatCast(x + way / length * d);
            };
            try e.push(states);
            for (try e.see(item, &.{}), pulls) |x, y| sum.* += @as(f64, x) * y;
        }
        const share = (sums[0] - sums[1]) / (2 * step * length);
        print("  a walk of {d} along the card's gradient: {d:.4} of the change it says\n", .{ step, share });
        if (@abs(share - 1) < @abs(nearest - 1)) nearest = share;
    }
    for (m.params, own) |*p, w| @memcpy(p.w, w);
    try e.push(states);
    return @abs(nearest - 1) < 0.05;
}

fn load(bits: Bits, away: ?usize, tokens: usize, words: usize, states: []const train.optimizer.State) !bool {
    const c = &S.the_card;
    const e = &S.engine;
    try e.init(&S.memory, &S.model, .{ .tokens = tokens, .words = words, .bits = bits });
    try c.open();
    const room = try c.free() -| (512 << 20);
    print("{s}, {d} MB free; all blocks on it would need {d} MB\n", .{ c.name, try c.free() >> 20, e.d.used >> 20 });
    if (away) |x| try e.putAway(x) else _ = try e.fit(room);
    print("{d} blocks wait in RAM, {d} MB; {d} MB on the card\n", .{ e.plan.away, e.ramBytes() >> 20, e.d.used >> 20 });
    if (e.d.used > room) {
        print("that is more than there is\n", .{});
        return false;
    }
    const from = card.now();
    const bytes = e.ramBytes();
    const ram: []u8 = if (bytes == 0) &.{} else c.pin(bytes) orelse return error.NotEnoughMemory;
    try e.fill(try c.load(e.d.used), ram);
    try e.push(states);
    print("loaded in {d} ms\n", .{ms(from)});
    return true;
}
fn statesOf() ![]train.optimizer.State {
    const states = try S.memory.take(train.optimizer.State, S.model.params.len);
    for (states, S.model.params) |*x, *p| x.* = try .init(.eight, &S.memory, p.w.len);
    return states;
}

fn real(path: []const u8, tokens: usize, bits: Bits, away: ?usize) !bool {
    var map = try train.files.Map.open(path);
    defer map.close();
    try open(map.bytes);
    const m = &S.model;
    for (m.params, 0..) |*p, i| if (i % 2 == 1) for (p.w, 0..) |*w, k| {
        w.* = @floatCast((train.random.unit(90 + i, k) - 0.5) * 0.01);
    };
    // The processor's answers, with room for those alone.
    const small = try itemOf(8, 20);
    try m.prepare(&S.memory, 64, 20, true, false);
    const small_pulls = try S.memory.take(f32, small.x.len);
    for (small_pulls, 0..) |*v, i| v.* = @floatCast((train.random.unit(4, i) - 0.5) * 1e-3);
    const files_say: Says = try .room(small.x.len);
    try files_say.processor(&small, small_pulls);
    // A file in 6 bits lies on the card as it is.
    const same = bits == .six and Bits.best(m) == .six;
    const rounded: Says = try .room(small.x.len);
    const saved = try S.memory.take([7]Rows, m.blocks.len);
    const has_rounded = !same and try asOnCard(bits, saved);
    if (has_rounded) {
        try rounded.processor(&small, small_pulls);
        for (m.blocks, saved) |*b, *s| for (&b.linear, s) |*x, own| {
            x.weight = own;
        };
        S.second.close();
        _ = rounded.compare("the processor with the card's numbers, from that with the file's: what the rounding does", &files_say, 0);
    }

    const words = 100;
    try m.prepareStart(&S.memory, tokens * tokens, words);
    const states = try statesOf();
    if (!try load(bits, away, tokens * tokens, words, states)) return false;
    const e = &S.engine;
    const c = &S.the_card;
    const got: Says = try .room(small.x.len);
    try got.onCard(&small, small_pulls);
    if (has_rounded) _ = got.compare("the card, from the processor with the file's numbers", &files_say, 0);
    var good = got.compare("the card, from the processor with the same numbers", if (has_rounded) &rounded else &files_say, if (has_rounded or same or bits == .sixteen) 0.02 else 0);
    if (!try walk(&small, small_pulls, &got, states)) {
        print("  the card's gradient is not that of its answers: WRONG\n", .{});
        good = false;
    }

    const item = try itemOf(tokens, words);
    const pulls = try S.memory.take(f32, item.x.len);
    for (pulls, 0..) |*v, i| v.* = @floatCast((train.random.unit(3, i) - 0.5) * 1e-4);
    const gauge = card.Gauge.open(c);
    var first: f64 = 0;
    var from: u64 = 0;
    for (0..3) |i| {
        try e.forget();
        from = card.now();
        _ = try e.see(&item, &.{});
        const there = ms(from);
        try e.learn(pulls, &.{});
        try e.d.wait();
        const both = ms(from);
        const square = try e.square();
        const now: card.Gauge.Now = if (gauge) |*g| g.read() else .{};
        print("  {d}: {d} ms, {d} of them only there; gradient {e:.6}; {d} C, {d:.0} W\n", .{ i, both, there, @sqrt(square), now.celsius orelse 0, now.watts orelse 0 });
        if (i == 0) first = square;
        if (square != first or !std.math.isFinite(square) or square == 0) {
            print("the same step gave other numbers, or none\n", .{});
            good = false;
        }
        if ((now.celsius orelse 0) >= 85) Sleep(15_000);
    }
    from = card.now();
    for (0..m.params.len) |i| try e.update(i, &.{ .step = 1, .rate = 1e-4, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 });
    try e.d.wait();
    c.addTimes();
    print("the optimizer: {d} ms; copies {d:.0} ms, the card waited {d:.0} ms for them\n", .{ ms(from), c.aside.copying, c.aside.waiting });
    return good;
}

const most_pictures = 2;
const levels = 4;
const looks_most = most_pictures * levels;
fn onward(_: *anyopaque, _: train.prepare.Watch.Part, _: usize, _: usize) bool {
    return false;
}
fn learn(path: []const u8, vae: []const u8, coder: []const u8, folder: []const u8, side: usize) !bool {
    const flow = train.flow;
    var b: [4096]u8 = undefined;
    var list_file = try train.files.Map.open(try train.files.join(&b, folder, "rows.jsonl"));
    defer list_file.close();
    var list: train.rows.Rows = .{};
    try list.read(&S.memory, list_file.bytes, folder, "sbzork");
    const sizes = train.rows.Sizes.of(side, true) orelse return error.WrongArguments;
    const p = &S.prepared;
    const how: train.prepare.How = .{ .folder = "train-picture-card-check", .side = side };
    {
        try S.coder.open(&S.pool, vae, coder, sizes.list[0]);
        defer S.coder.close();
        try p.make(&S.memory, &S.coder, list.list[0..@min(most_pictures, list.list.len)], &how, .{ .context = p, .step = onward });
    }
    defer p.clear();

    var map = try train.files.Map.open(path);
    defer map.close();
    try open(map.bytes);
    const m = &S.model;
    // As a run begins: b is nothing, so only b's gradients are there.
    var tokens: usize = 0;
    for (0..p.pictures.len) |i| tokens = @max(tokens, p.sizeOf(i).pixels() / 256);
    try m.prepareStart(&S.memory, tokens, p.most_words);
    const states = try statesOf();
    const n = p.pictures.len * levels;
    const looks = try S.memory.take(flow.Look, n);
    const room = try S.memory.take(f32, tokens * flow.patch);
    for (looks, 0..) |*x, i| {
        const at = i / levels;
        const size = p.sizeOf(at);
        const count = size.pixels() / 256 * flow.patch;
        const picture = try S.memory.take(f32, count);
        try p.latentsOf(at, 0, room[0..count]);
        flow.toTokens(room[0..count], size.high / 8, size.wide / 8, picture);
        const words = try S.memory.take(f32, p.most_words * p.word_width);
        const said = try p.wordsOf(at, 0, words);
        x.* = .{ .high = size.high / 16, .wide = size.wide / 16, .picture = picture, .words = words[0 .. said * p.word_width], .level = (flow.Levels{}).fixed(i % levels, levels), .key = i };
    }
    var f: flow.Flow(f32) = try .init(&S.memory, tokens, flow.patch, 0);
    var outs: [2][looks_most][]f32 = undefined;
    for (&outs) |*all| for (all[0..n], looks) |*x, *l| {
        x.* = try S.memory.take(f32, l.picture.len);
    };
    var grads: [2][][]f32 = undefined;
    for (&grads) |*all| {
        all.* = try S.memory.take([]f32, m.params.len);
        for (all.*, m.params) |*x, *q| x.* = try S.memory.take(f32, q.g.len);
    }
    var good = true;
    for ([_]Bits{ .sixteen, .eight, .six, .four }, [_][]const u8{ "16", "8", "6", "4" }, 0..) |bits, name, i| {
        if (!try load(bits, null, tokens, p.most_words, states)) return false;
        const e = &S.engine;
        const to = @min(i, 1);
        try e.forget();
        var loss: f64 = 0;
        var off: f64 = 0;
        var left: f64 = 0;
        for (looks, 0..) |*l, k| {
            const one = try f.pass(e, l, 1 / @as(f64, @floatFromInt(n)), &.{});
            loss += one / @as(f64, @floatFromInt(n));
            @memcpy(outs[to][k], m.out[0..l.picture.len]);
            var a: Apart = .{};
            a.add(outs[to][k], outs[0][k]);
            off += a.off;
            left += one * @as(f64, @floatFromInt(l.picture.len));
        }
        for (grads[to], 0..) |g, k| try e.gradient(k, g);
        print("{s} bits: loss {d:.5}", .{ name, loss });
        if (i > 0) print("; the answers move by {d:.3} of what is left to learn; gradient off by {d:.3}, cosine {d:.4}", .{ @sqrt(off / left), between(grads[1], grads[0]).share(), cosine(grads[1], grads[0]) });
        print("\n", .{});
        if (!std.math.isFinite(loss)) good = false;
        if (i == 0) {
            try e.forget();
            for (looks) |*l| {
                var other = l.*;
                other.key += 1000;
                _ = try f.pass(e, &other, 1 / @as(f64, @floatFromInt(n)), &.{});
            }
            for (grads[1], 0..) |g, k| try e.gradient(k, g);
            print("16 bits, other noise: gradient off by {d:.3}, cosine {d:.4}\n", .{ between(grads[1], grads[0]).share(), cosine(grads[1], grads[0]) });
        }
        S.the_card.close();
    }
    return good;
}
fn between(got: []const []f32, want: []const []f32) Apart {
    var a: Apart = .{};
    for (got, want) |x, y| a.add(x, y);
    return a;
}
fn cosine(a: []const []f32, b: []const []f32) f64 {
    var sums: [3]f64 = @splat(0);
    for (a, b) |p, q| for (p, q) |x, y| {
        sums[0] += @as(f64, x) * y;
        sums[1] += @as(f64, x) * x;
        sums[2] += @as(f64, y) * y;
    };
    return sums[0] / @sqrt(@max(sums[1] * sums[2], 1e-60));
}
