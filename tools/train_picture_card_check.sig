//! Tries the picture model's training on the graphics card:
//!
//!   train_picture_card_check tests       small models against the processor
//!   train_picture_card_check real TRANSFORMER.gguf SIDE BITS [AWAY]
//!   train_picture_card_check numbers TRANSFORMER.gguf BITS [AWAY]
//!   train_picture_card_check trace TRANSFORMER.gguf SIDE BITS [AWAY]
//!   train_picture_card_check truth TRANSFORMER.gguf
//!   train_picture_card_check learn TRANSFORMER.gguf VAE TEXT_ENCODER PICTURES SIDE
//!
//! `real` compares two made-up items of 128 by 128 pixels and other levels of
//! noise with the processor in 32 bits, which has the numbers of the card,
//! rounded to BITS (4, 6, 8, 16, or `file`: each matrix as the file has it).
//! It is right when each block alone, given the processor's input and pull,
//! does as the processor; and when at the end the card is off by no more than
//! twice what the processor itself moves when what goes from block to block is
//! rounded to bf16, as is usual elsewhere. The model makes small errors large on
//! its way back, so a fixed limit there would judge the model. A walk along the
//! gradient is shown, and judges nothing. At last it learns from a made-up
//! picture of SIDE by SIDE pixels with 100 words, on attention's adapters of
//! rank 16, and says how long a step takes and what memory, also without the
//! second part of queries and keys. AWAY blocks wait in RAM, else as few as
//! must. The same step twice must give the same numbers.
//!
//! `numbers` reads every matrix of the blocks back from the card as its products
//! see it, and compares it bit by bit with what the processor unpacks.
//!
//! `trace` finds where card and processor part: after each block there and back,
//! once all the way, and once with the processor's own input, so that only the
//! block itself can be wrong. Then the same for each step within the first
//! block that is worse than the others, also without the second part of queries
//! and keys. With SIDE 128 the item is the first of `real`.
//!
//! `truth` needs no card: does the processor's gradient agree with a walk along
//! it, and how far do its answer and gradients move when only the input is
//! rounded to bf16, or what goes from block to block, as in bf16 training
//! elsewhere? What moves so much by itself cannot agree better on the card.
//!
//! `learn` asks what the rounding means for learning: for some pictures of the
//! folder (it has a rows.jsonl) at four levels of noise, the loss and the loss's
//! gradients with 16 bits, the file's own, 8 and 4, beside the size of what the model has
//! left to learn. And the same with other noise, which every step has. It
//! judges nothing but that the numbers are numbers.
//!
//! Ends with PASS or FAIL.
//!
//! It is built with src/train/picture_root.sig as `train`, not with root.sig.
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
    if (n == 2 and std.mem.eql(u8, given[0], "truth")) return truth(given[1]);
    if (n >= 3 and std.mem.eql(u8, given[0], "numbers")) return numbers(given[1], try bitsOf(given[2]), if (n > 3) try std.fmt.parseInt(usize, given[3], 10) else null);
    if (n < 4) return error.WrongArguments;
    const tokens = try sideOf(given[2]) / 16;
    const bits = try bitsOf(given[3]);
    const away: ?usize = if (n > 4) try std.fmt.parseInt(usize, given[4], 10) else null;
    if (std.mem.eql(u8, given[0], "trace")) return trace(given[1], tokens, bits, away);
    if (std.mem.eql(u8, given[0], "real")) return real(given[1], tokens, bits, away);
    return error.WrongArguments;
}
fn bitsOf(text: []const u8) !Bits {
    for ([_][]const u8{ "4", "6", "8", "16", "file" }, [_]Bits{ .four, .six, .eight, .sixteen, .own }) |name, bits| if (std.mem.eql(u8, text, name)) return bits;
    return error.WrongArguments;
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
/// Adapters as after some steps: b is not nothing.
fn openLearned(bytes: []const u8) !void {
    try open(bytes);
    for (S.model.params, 0..) |*p, i| if (i % 2 == 1) for (p.w, 0..) |*w, k| {
        w.* = @floatCast((train.random.unit(90 + i, k) - 0.5) * 0.01);
    };
}
/// The pulls that go with an item.
fn pullsOf(n: usize, which: usize) ![]f32 {
    const pulls = try S.memory.take(f32, n);
    for (pulls, 0..) |*v, i| v.* = @floatCast((train.random.unit(4 + 10 * which, i) - 0.5) * 1e-3);
    return pulls;
}
/// Are the matrix's numbers on the card those of the file?
fn kept(bits: Bits, x: *const Model.Linear) bool {
    return switch (bits.at(x)) {
        .sixteen => true,
        .six => train.picture_card.lies(x.weight, .q6_k),
        .eight => train.picture_card.lies(x.weight, .q8_0),
        else => false,
    };
}
fn allKept(bits: Bits) bool {
    for (S.model.blocks) |*b| for (&b.linear) |*x| if (!kept(bits, x)) return false;
    return true;
}
/// Packed rows from the start of `to`.
fn packedRows(bits: Bits, to: []const u8, cols: usize) Rows {
    return .{ .ptr = to.ptr, .stride = cols, .kind = .boxed, .type = switch (bits) {
        .four => .q4_0,
        .six => .q6_k,
        else => .q8_0,
    } };
}
fn itemOf(tokens: usize, words: usize, which: usize) !Model.Item {
    const s = &S.model.shape;
    const x = try S.memory.take(f32, tokens * tokens * s.patch);
    const w = try S.memory.take(f32, words * s.word_width);
    for (x, 0..) |*v, i| v.* = @floatCast(train.random.unit(1 + 10 * which, i) * 4 - 2);
    for (w, 0..) |*v, i| v.* = @floatCast(train.random.unit(2 + 10 * which, i) * 4 - 2);
    return .{ .high = tokens, .wide = tokens, .x = x, .words = w, .time = if (which == 0) 0.3 else 0.8 };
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
    fn answerOff(s: *const Says, want: *const Says) f64 {
        var a: Apart = .{};
        a.add(s.out, want.out);
        return a.share();
    }
    /// Prints how far apart two are.
    fn compare(s: *const Says, what: []const u8, want: *const Says) void {
        print("{s}\n  the answer: off by {e:.1} of its length\n", .{ what, s.answerOff(want) });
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
    }
};
/// Gives the processor the weights as they are on the card. False: there is
/// no room.
fn asOnCard(bits: Bits) !bool {
    var need: u64 = 0;
    for (S.model.blocks) |*b| for (&b.linear) |*x| {
        if (x.in % 256 != 0) return false;
        need += x.out * bits.at(x).rowBytes(x.in);
    };
    if (train.memory.free()) |free| if (free < need + (2 << 30)) {
        print("{d} MB of RAM would be needed for the card's numbers\n", .{need >> 20});
        return false;
    };
    for (S.model.blocks) |*b| for (&b.linear) |*x| {
        const its = bits.at(x);
        const to = try S.second.take(u8, x.out * its.rowBytes(x.in));
        if (!train.picture_card.pack(its, &S.pool, x.weight, x.out, x.in, to)) return error.NotANumber;
        x.weight = packedRows(its, to, x.in);
    };
    return true;
}
/// Walks a little along a gradient, both ways: how much of the change that it
/// says is there, by the answers of the same side; without `states` that is the
/// processor. True when two steps, one after the other, find all of it: short
/// ones drown in the rounding, long ones leave the straight line.
fn walk(item: *const Model.Item, pulls: []const f32, says: *const Says, states: ?[]const train.optimizer.State, lengths: []const f64) !bool {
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
    var good = false;
    var before = false;
    for (lengths) |step| {
        var sums: [2]f64 = @splat(0);
        for (&sums, [_]f64{ step, -step }) |*sum, way| {
            for (m.params, own, says.g) |*p, w, g| for (p.w, w, g) |*o, x, d| {
                o.* = @floatCast(x + way / length * d);
            };
            if (states) |s| try e.push(s);
            const out = if (states != null) try e.see(item, &.{}) else try m.see(item, &.{});
            for (out, pulls) |x, y| sum.* += @as(f64, x) * y;
        }
        const share = (sums[0] - sums[1]) / (2 * step * length);
        print("  a walk of {d} along the {s}'s gradient: {d:.4} of the change it says\n", .{ step, if (states == null) "processor" else "card", share });
        const near = @abs(share - 1) < 0.05;
        good = good or (near and before);
        before = near;
    }
    for (m.params, own) |*p, w| @memcpy(p.w, w);
    if (states) |s| try e.push(s);
    return good;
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
    defer S.second.close();
    try openLearned(map.bytes);
    const m = &S.model;
    const words = 100;
    try m.prepare(&S.memory, tokens * tokens, words, true, false);
    const states = try statesOf();
    if (!try load(bits, away, tokens * tokens, words, states)) return false;
    const e = &S.engine;
    const c = &S.the_card;
    // From here on the processor has the card's numbers.
    const same = allKept(bits) or try asOnCard(bits);
    var good = same;
    if (!same) print("NOT COMPARED: the processor has the file's numbers, the card others. So this cannot pass\n", .{});

    const patch = m.shape.patch;
    const way: Way = try .room(64 * patch);
    const moved: Says = try .room(64 * patch);
    const got: Says = try .room(64 * patch);
    const table = try S.memory.take(Off, m.blocks.len);
    for (0..2) |which| {
        const small = try itemOf(8, 20, which);
        const small_pulls = try pullsOf(small.x.len, which);
        print("item {d}, time {d:.1}\n", .{ which + 1, small.time });
        try betweenInBrains(&small, small_pulls, &moved);
        // Last, because its steps are what the blocks are given.
        way.go(&small, small_pulls);
        moved.compare("the processor with bf16 between the blocks, from itself", &way.says);
        try got.onCard(&small, small_pulls);
        got.compare("the card, from the processor", &way.says);
        const answer = got.answerOff(&way.says) / @max(moved.answerOff(&way.says), 1e-60);
        const gradient = between(got.g, way.says.g).share() / @max(between(moved.g, way.says.g).share(), 1e-60);
        const near = answer < 2 and gradient < 2;
        print("  beside what the processor moved: the answer {d:.2} times, the gradients {d:.2} times; limit 2: {s}\n", .{ answer, gradient, if (near) "right" else "WRONG" });
        if (!near) good = false;
        try alone(&way, table);
        if (!blocksRight(table)) good = false;
        if (which == 0) _ = try walk(&small, small_pulls, &got, states, &.{ 0.02, 0.05, 0.1 });
    }

    const item = try itemOf(tokens, words, 0);
    const pulls = try S.memory.take(f32, item.x.len);
    for (pulls, 0..) |*v, i| v.* = @floatCast((train.random.unit(3, i) - 0.5) * 1e-4);
    const gauge = card.Gauge.open(c);
    var first: f64 = 0;
    var from: u64 = 0;
    for (0..5) |i| {
        e.fine = i < 3;
        if (i == 3) print("  queries and keys in bf16 alone:\n", .{});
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
        if ((e.fine and square != first) or !std.math.isFinite(square) or square == 0) {
            print("the same step gave other numbers, or none\n", .{});
            good = false;
        }
        if ((now.celsius orelse 0) >= 85) Sleep(15_000);
    }
    e.fine = true;
    from = card.now();
    for (0..m.params.len) |i| try e.update(i, &.{ .step = 1, .rate = 1e-4, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 });
    try e.d.wait();
    c.addTimes();
    print("the optimizer: {d} ms; copies {d:.0} ms, the card waited {d:.0} ms for them\n", .{ ms(from), c.aside.copying, c.aside.waiting });
    return good;
}

// ── The numbers on the card ─────────────────────────────────────────────────

const Module = train.model.Module;
const some_rows = 256;
/// Rows of a matrix as the card has them, beside the processor's.
const Beside = struct {
    const Row = struct { wrong: usize = 0, moved: f64 = 0, all: f64 = 0 };
    card: []const u16,
    line: usize,
    cols: usize,
    /// What the card was given, and what the file has.
    held: Rows,
    file: Rows,
    out: []Row,
    pub fn run(b: *const Beside, i: usize) void {
        var r: Row = .{};
        var from: usize = 0;
        while (from < b.cols) : (from += 256) {
            var x: [256]f32 = undefined;
            var y: [256]f32 = undefined;
            const n: usize = @min(256, b.cols - from);
            for (b.held.part(i, from, x[0..n]), b.file.part(i, from, y[0..n]), b.card[i * b.line + from ..][0..n]) |h, f, got| {
                r.wrong += @intFromBool(train.kernels.toBrain(h) != got);
                r.moved += (@as(f64, h) - f) * (@as(f64, h) - f);
                r.all += @as(f64, f) * f;
            }
        }
        b.out[i] = r;
    }
};
fn numbers(path: []const u8, bits: Bits, away: ?usize) !bool {
    var map = try train.files.Map.open(path);
    defer map.close();
    try open(map.bytes);
    const m = &S.model;
    try m.prepareStart(&S.memory, 64, 20);
    if (!try load(bits, away, 64, 20, try statesOf())) return false;
    const e = &S.engine;
    const most = @max(m.shape.inner, m.shape.width);
    const halves = try S.memory.take(u16, some_rows * train.kernels.lineOf(most));
    const bytes = try S.memory.take(u8, some_rows * most * 2);
    var out: [some_rows]Beside.Row = undefined;
    const from = card.now();
    var wrong_in: usize = 0;
    var as_filed: [5]usize = @splat(0);
    var rounded: [5]usize = @splat(0);
    var worst: f64 = 0;
    for (m.blocks, 0..) |*b, l| for (&b.linear, std.enums.values(Module)) |*x, module| {
        const its = bits.at(x);
        const at = try e.matrixAt(l, module);
        const line = train.kernels.lineOf(x.in);
        var sum: Beside.Row = .{};
        var row: usize = 0;
        while (row < x.out) : (row += some_rows) {
            const n: usize = @min(some_rows, x.out - row);
            try e.d.get(std.mem.sliceAsBytes(halves[0 .. n * line]), at + row * line * 2);
            var file = x.weight;
            file.above += row;
            var held = file;
            if (its != .sixteen) {
                if (!train.picture_card.pack(its, &S.pool, file, n, x.in, bytes)) return error.NotANumber;
                held = packedRows(its, bytes, x.in);
            }
            S.pool.each(n, &Beside{ .card = halves, .line = line, .cols = x.in, .held = held, .file = file, .out = &out });
            for (out[0..n]) |r| {
                sum.wrong += r.wrong;
                sum.moved += r.moved;
                sum.all += r.all;
            }
        }
        const kind = @backingInt(its);
        if (sum.moved == 0) as_filed[kind] += 1 else {
            rounded[kind] += 1;
            worst = @max(worst, @sqrt(sum.moved / @max(sum.all, 1e-60)));
        }
        if (sum.wrong == 0) continue;
        wrong_in += 1;
        if (wrong_in <= 20) print("  block {d}, {t}, {d} by {d}, {t}: {d} numbers are not the processor's: WRONG\n", .{ l, module, x.out, x.in, its, sum.wrong });
    };
    for (as_filed, rounded, 0..) |a, r, i| if (a + r > 0) {
        print("  {t}: {d} matrices with the file's numbers, {d} rounded once more\n", .{ std.enums.values(Bits)[i], a, r });
    };
    print("rounding moves a matrix by {e:.1} of its length at most; {d} matrices are unpacked wrong; {d} ms\n", .{ worst, wrong_in, ms(from) });
    return wrong_in == 0;
}

// ── Where card and processor part ───────────────────────────────────────────

/// What a number format would do to these numbers.
fn describe(x: []const f32) void {
    var top: f64 = 0;
    var square: f64 = 0;
    var counts: [4]usize = @splat(0);
    for (x) |v| {
        const a = @abs(@as(f64, v));
        top = @max(top, a);
        square += a * a;
        counts[0] += @intFromBool(a > 65504);
        counts[1] += @intFromBool(a == 0);
        counts[2] += @intFromBool(a > 0 and a < 0x1p-14);
        counts[3] += @intFromBool(a > 0 and a < 0x1p-126);
    }
    const n: f64 = @floatFromInt(x.len);
    print(" largest {e:.1}, {d:.0} times the usual; ", .{ top, top / @max(@sqrt(square / n), 1e-60) });
    for (counts, [_][]const u8{ "over f16", "zero", "under f16", "under bf16" }) |c, name| if (c > 0) {
        print("{d:.2} % {s}, ", .{ @as(f64, @floatFromInt(c)) * 100 / n, name });
    };
    print("\n", .{});
}
/// The processor's steps within a block, and how far the card is from each.
const Steps = struct {
    const most = 40;
    names: [most][]const u8 = undefined,
    want: [most][]f32 = undefined,
    /// With queries and keys in two parts, and in bf16 alone.
    apart: [2][most]?Apart = @splat(@splat(null)),
    n: usize = 0,
    got: []f32,
    halves: []u16,

    fn keep(raw: *anyopaque, name: []const u8, x: []const f32) void {
        const s: *Steps = @ptrCast(@alignCast(raw));
        if (s.n == most) return;
        const own = S.second.take(f32, x.len) catch return;
        @memcpy(own, x);
        s.names[s.n] = name;
        s.want[s.n] = own;
        s.n += 1;
    }
    fn beside(raw: *anyopaque, name: []const u8, at: u64, lies: Engine.Lies, cols: usize) train.picture_card.Error!void {
        const s: *Steps = @ptrCast(@alignCast(raw));
        const i = for (s.names[0..s.n], 0..) |own, k| {
            if (std.mem.eql(u8, own, name)) break k;
        } else return;
        const want = s.want[i];
        const n = want.len / cols;
        const got = s.got[0..want.len];
        const e = &S.engine;
        const brain = train.kernels.fromBrain;
        switch (lies) {
            .plain => try e.d.get(std.mem.sliceAsBytes(got), at),
            .lines => {
                const line = train.kernels.lineOf(cols);
                try e.d.get(std.mem.sliceAsBytes(s.halves[0 .. n * line]), at);
                for (0..n) |t| for (got[t * cols ..][0..cols], s.halves[t * line ..][0..cols]) |*o, x| {
                    o.* = brain(x);
                };
            },
            .heads => {
                const heads = S.model.shape.heads;
                const size = S.model.shape.head();
                try e.d.get(std.mem.sliceAsBytes(s.halves[0 .. n * heads * e.lanes]), at);
                for (0..heads) |h| for (0..n) |t| for (got[(t * heads + h) * size ..][0..size], s.halves[(h * n + t) * e.lanes ..][0..size]) |*o, x| {
                    o.* = brain(x);
                };
            },
        }
        var a: Apart = .{};
        a.add(got, want);
        s.apart[@intFromBool(!e.fine)][i] = a;
    }
};
/// The first block on the way that is much worse than the others, or the worst.
fn firstBad(off: []const f64, back: bool) usize {
    var sorted: [256]f64 = undefined;
    @memcpy(sorted[0..off.len], off);
    std.mem.sort(f64, sorted[0..off.len], {}, std.sort.asc(f64));
    const usual = sorted[off.len / 2];
    var worst: usize = 0;
    for (0..off.len) |k| {
        const i = if (back) off.len - 1 - k else k;
        if (off[i] > 3 * usual) return i;
        if (off[i] > off[worst]) worst = i;
    }
    return worst;
}
/// How far `got` is from `want`, beside what the block changed of `before`.
fn ofChange(got: []const f32, want: []const f32, before: []const f32) f64 {
    var off: f64 = 0;
    var change: f64 = 0;
    for (got, want, before) |g, w, b| {
        off += (@as(f64, g) - w) * (@as(f64, g) - w);
        change += (@as(f64, w) - b) * (@as(f64, w) - b);
    }
    return @sqrt(off / @max(change, 1e-60));
}
fn gradientsApart(l: usize, want: []const []f32) !f64 {
    var a: Apart = .{};
    for (&S.model.blocks[l].linear) |*x| if (x.a < want.len) for ([_]u32{ x.a, x.b }) |i| {
        const got = try S.second.take(f32, want[i].len);
        try S.engine.gradient(i, got);
        a.add(got, want[i]);
    };
    return a.share();
}
/// First block that has adapters: those that see picture and caption.
fn firstBlock() usize {
    return 2 * S.model.shape.refiners;
}
/// The processor's way there and back, with all that goes from block to block:
/// what they take stays in the model, `arrives` has the pull that comes to
/// each, and behind the last that on its answer.
const Way = struct {
    arrives: [][]f32,
    says: Says,

    fn room(out: usize) !Way {
        const m = &S.model;
        const arrives = try S.memory.take([]f32, m.blocks.len + 1);
        for (arrives[firstBlock()..]) |*x| x.* = try S.memory.take(f32, (m.most_picture + m.most_words) * m.shape.width);
        return .{ .arrives = arrives, .says = try .room(out) };
    }
    fn go(w: *const Way, item: *const Model.Item, pulls: []const f32) void {
        const m = &S.model;
        const from = card.now();
        const count = m.blocks.len;
        m.begin(item);
        for (0..count) |l| m.blockThere(l, m.next(l), &.{});
        @memcpy(w.says.out, m.finish());
        const all = (m.picture + m.words) * m.shape.width;
        for (m.params) |*p| @memset(p.g, 0);
        m.beginBack(pulls);
        @memcpy(w.arrives[count][0..all], m.d_x[0..all]);
        var l = count;
        while (l > firstBlock()) {
            l -= 1;
            if (l + 1 < count) m.blockThere(l, m.d_y, &.{});
            m.blockBack(l, &.{});
            @memcpy(w.arrives[l][0..all], m.d_x[0..all]);
        }
        for (w.says.g, m.params) |x, *p| @memcpy(x, p.g);
        print("the processor: {d} ms there and back\n", .{ms(from)});
    }
};
/// How far a block of the card is from the processor's: all the way and alone,
/// there, back, and its adapters' gradients.
const Off = struct { there: f64 = 0, there_alone: f64 = 0, back: f64 = 0, back_alone: f64 = 0, g: f64 = 0, g_alone: f64 = 0 };
/// Each block of the card alone, from the processor's numbers of `way`, whose
/// item the card has seen.
fn alone(way: *const Way, table: []Off) !void {
    const m = &S.model;
    const e = &S.engine;
    const all = (m.picture + m.words) * m.shape.width;
    const got = try S.memory.take(f32, all);
    try e.forget();
    for (table, 0..) |*t, i| {
        const n = m.span(i).n * m.shape.width;
        try e.d.put(e.inputs[i], std.mem.sliceAsBytes(m.inputs[i][0..n]));
        try e.goThere(i, e.dh, &.{});
        try e.d.get(std.mem.sliceAsBytes(got[0..n]), e.dh);
        t.there_alone = ofChange(got[0..n], m.next(i)[0..n], m.inputs[i][0..n]);
        if (i < firstBlock()) continue;
        try e.d.put(e.dx, std.mem.sliceAsBytes(way.arrives[i + 1][0..all]));
        try e.goBack(i, e.dx, &.{});
        try e.d.get(std.mem.sliceAsBytes(got), e.dx);
        t.back_alone = ofChange(got, way.arrives[i][0..all], way.arrives[i + 1][0..all]);
        t.g_alone = try gradientsApart(i, way.says.g);
    }
}
fn blocksRight(table: []const Off) bool {
    var there: usize = 0;
    var g: usize = firstBlock();
    var good = true;
    for (table, 0..) |t, i| {
        if (!(t.there_alone < 0.03) or !(t.g_alone < 0.1)) good = false;
        if (t.there_alone > table[there].there_alone) there = i;
        if (t.g_alone > table[g].g_alone) g = i;
    }
    print("  each block alone: at most {e:.1} there, in block {d}, limit 3e-2; gradients at most {e:.1}, in block {d}, limit 1e-1: {s}\n", .{ table[there].there_alone, there, table[g].g_alone, g, if (good) "right" else "WRONG" });
    return good;
}
fn trace(path: []const u8, tokens: usize, bits: Bits, away: ?usize) !bool {
    var map = try train.files.Map.open(path);
    defer map.close();
    defer S.second.close();
    try openLearned(map.bytes);
    const m = &S.model;
    const words = 20;
    const item = try itemOf(tokens, words, 0);
    try m.prepare(&S.memory, tokens * tokens, words, true, false);
    const pulls = try pullsOf(item.x.len, 0);
    const count = m.blocks.len;
    const first = firstBlock();
    if (count > 256 or first >= count) return error.WrongArguments;
    const way: Way = try .room(item.x.len);
    way.go(&item, pulls);
    const all = (m.picture + m.words) * m.shape.width;
    const arrives = way.arrives;
    const g = way.says.g;

    if (!try load(bits, away, tokens * tokens, words, try statesOf())) return false;
    if (!allKept(bits)) print("the card's numbers are not all the file's: what is apart is also their rounding\n", .{});
    const e = &S.engine;
    const got = try S.memory.take(f32, all);
    const table = try S.memory.take(Off, count);
    // All the way, as `see` and `learn` go.
    try e.begin(&item);
    for (table, 0..) |*t, i| {
        try e.goThere(i, e.next(i), &.{});
        const n = m.span(i).n * m.shape.width;
        try e.d.get(std.mem.sliceAsBytes(got[0..n]), e.next(i));
        var a: Apart = .{};
        a.add(got[0..n], m.next(i)[0..n]);
        t.there = a.share();
    }
    try e.forget();
    try e.beginBack(pulls);
    try e.d.get(std.mem.sliceAsBytes(got), e.dx);
    var start: Apart = .{};
    start.add(got, arrives[count]);
    var l = count;
    while (l > first) {
        l -= 1;
        if (l + 1 < count) try e.goThere(l, e.dh, &.{});
        try e.goBack(l, e.dx, &.{});
        try e.d.get(std.mem.sliceAsBytes(got), e.dx);
        var a: Apart = .{};
        a.add(got, arrives[l]);
        table[l].back = a.share();
        table[l].g = try gradientsApart(l, g);
    }
    try alone(&way, table);
    print("there: how far what a block gives is off, all the way; alone, of what the block adds; its numbers\n", .{});
    for (table, 0..) |t, i| {
        print("  {d:2}: {e:.1}; {e:.1};", .{ i, t.there, t.there_alone });
        describe(m.next(i)[0 .. m.span(i).n * m.shape.width]);
    }
    print("back: the pull on what a block takes, the same way; its adapters' gradients, all the way and alone; the pull's numbers\n  start: {e:.1}\n", .{start.share()});
    l = count;
    while (l > first) {
        l -= 1;
        const t = table[l];
        print("  {d:2}: {e:.1}; {e:.1}; gradients {e:.1}; {e:.1};", .{ l, t.back, t.back_alone, t.g, t.g_alone });
        describe(arrives[l]);
    }

    const off = try S.memory.take(f64, count);
    for (off, table) |*o, t| o.* = t.there_alone;
    const bad_there = firstBad(off, false);
    for (off, table) |*o, t| o.* = t.back_alone;
    const bad_back = first + firstBad(off[first..], true);
    const room = (m.picture + m.words) * @max(m.shape.inner, m.shape.heads * e.lanes);
    var steps: Steps = .{ .got = try S.memory.take(f32, room), .halves = try S.memory.take(u16, room + 16 * (m.picture + m.words)) };
    for ([_]usize{ bad_there, bad_back }, 0..) |at, turn| {
        if (turn == 1 and at == bad_there) break;
        S.second.close();
        steps.n = 0;
        steps.apart = @splat(@splat(null));
        m.watch = .{ .context = &steps, .see = Steps.keep };
        m.blockThere(at, m.d_y, &.{});
        if (at >= first) {
            @memcpy(m.d_x[0..all], arrives[at + 1]);
            m.blockBack(at, &.{});
        }
        m.watch = null;
        e.watch = .{ .context = &steps, .see = Steps.beside };
        for ([_]bool{ false, true }) |fine| {
            e.fine = fine;
            try e.goThere(at, e.dh, &.{});
            if (at < first) continue;
            try e.d.put(e.dx, std.mem.sliceAsBytes(arrives[at + 1]));
            try e.goBack(at, e.dx, &.{});
        }
        e.watch = null;
        print("inside block {d}, the worst or first bad one {s}:\n", .{ at, if (bad_there == bad_back) "there and back" else if (turn == 0) "there" else "back" });
        for (steps.names[0..steps.n], steps.want[0..steps.n], steps.apart[0][0..steps.n], steps.apart[1][0..steps.n]) |name, want, a, coarse| {
            if (a) |x| print("  {s}: off by {e:.1}, by {e:.1} with queries and keys in bf16 alone;", .{ name, x.share(), if (coarse) |y| y.share() else 0 }) else print("  {s}: NOT COMPARED;", .{name});
            describe(want);
        }
    }
    return blocksRight(table);
}

// ── The processor's own truth ───────────────────────────────────────────────

fn toBrains(x: []f32) void {
    const k = train.kernels;
    for (x) |*v| v.* = k.fromBrain(k.toBrain(v.*));
}
/// What the processor says when all that goes from block to block on the way
/// there is rounded to bf16.
fn betweenInBrains(item: *const Model.Item, pulls: []const f32, says: *const Says) !void {
    const m = &S.model;
    m.begin(item);
    toBrains(m.inputs[0][0 .. m.span(0).n * m.shape.width]);
    if (m.shape.refiners > 0) toBrains(m.inputs[m.shape.refiners][0 .. m.words * m.shape.width]);
    for (0..m.blocks.len) |l| {
        const to = m.next(l);
        m.blockThere(l, to, &.{});
        toBrains(to[0 .. m.span(l).n * m.shape.width]);
    }
    @memcpy(says.out, m.finish());
    for (m.params) |*p| @memset(p.g, 0);
    try m.learn(pulls, &.{});
    for (says.g, m.params) |x, *p| @memcpy(x, p.g);
}
fn truth(path: []const u8) !bool {
    var map = try train.files.Map.open(path);
    defer map.close();
    try openLearned(map.bytes);
    const m = &S.model;
    const item = try itemOf(8, 20, 0);
    try m.prepare(&S.memory, 64, 20, true, false);
    const pulls = try pullsOf(item.x.len, 0);
    const says: Says = try .room(item.x.len);
    try says.processor(&item, pulls);
    // Longer ones leave the straight line of this model.
    const good = try walk(&item, pulls, &says, null, &.{ 0.02, 0.05 });
    if (!good) print("  not both within 5 %: WRONG\n", .{});

    const other: Says = try .room(item.x.len);
    const same = try itemOf(8, 20, 0);
    toBrains(@constCast(same.x));
    toBrains(@constCast(same.words));
    try other.processor(&same, pulls);
    other.compare("the processor with its input in bf16, from itself", &says);

    try betweenInBrains(&item, pulls, &other);
    other.compare("the processor with bf16 between the blocks, from itself", &says);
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
    for ([_]Bits{ .sixteen, .own, .eight, .four }, [_][]const u8{ "16", "the file's own", "8", "4" }, 0..) |bits, name, i| {
        if (!try load(bits, null, tokens, p.most_words, states)) return false;
        const e = &S.engine;
        const to: usize = @min(i, 1);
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
