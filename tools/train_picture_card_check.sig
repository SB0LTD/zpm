//! Tries the picture model's training on the graphics card:
//!
//!   train_picture_card_check tests       small models against the processor
//!   train_picture_card_check real TRANSFORMER.gguf SIDE BITS [AWAY]
//!
//! `real` first compares what the model says about 128 by 128 pixels with the
//! processor's answer, in 32 bits there. Then it learns from a made-up picture
//! of SIDE by SIDE pixels with 100 words, on attention's adapters of rank 16,
//! and says how long a step takes and what memory. BITS is 4, 8 or 16. AWAY
//! blocks wait in RAM, else as few as must. The same step twice must give the
//! same numbers. Ends with PASS or FAIL.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const card = train.card;
const print = std.debug.print;
const Model = train.model.Model(f32);
const Engine = train.picture_card.Engine;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var the_card: card.Card = .{};
    var times: card.Times = .{};
    var file: gen.weights.Gguf = .{};
    var model: Model = undefined;
    var engine: Engine = undefined;
    var words: [5][2048]u8 = undefined;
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
    var given: [5][]const u8 = undefined;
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
    if (n < 4 or !std.mem.eql(u8, given[0], "real")) return error.WrongArguments;
    const side = try std.fmt.parseInt(usize, given[2], 10);
    const bits: train.picture_card.Bits = switch (try std.fmt.parseInt(u8, given[3], 10)) {
        4 => .four,
        8 => .eight,
        16 => .sixteen,
        else => return error.WrongArguments,
    };
    if (side % 16 != 0 or side < 128 or side > 2048) return error.WrongArguments;
    return real(given[1], side / 16, bits, if (n > 4) try std.fmt.parseInt(usize, given[4], 10) else null);
}
fn ms(from: u64) u64 {
    return (card.now() - from) / 1_000_000;
}
fn itemOf(tokens: usize, words: usize) !Model.Item {
    const s = &S.model.shape;
    const x = try S.memory.take(f32, tokens * tokens * s.patch);
    const w = try S.memory.take(f32, words * s.word_width);
    for (x, 0..) |*v, i| v.* = @floatCast(train.random.unit(1, i) * 4 - 2);
    for (w, 0..) |*v, i| v.* = @floatCast(train.random.unit(2, i) * 4 - 2);
    return .{ .high = tokens, .wide = tokens, .x = x, .words = w, .time = 0.3 };
}

fn real(path: []const u8, tokens: usize, bits: train.picture_card.Bits, away: ?usize) !bool {
    const c = &S.the_card;
    var map = try train.files.Map.open(path);
    defer map.close();
    try S.file.open(map.bytes);
    S.model = .{ .shape = .{}, .pool = &S.pool, .scale = 1 };
    const m = &S.model;
    try train.load.fromGguf(m, &S.memory, &S.file);
    try train.load.adapters(m, &S.memory, 16, 7, .{});
    for (m.params, 0..) |*p, i| if (i % 2 == 1) for (p.w, 0..) |*w, k| {
        w.* = @floatCast((train.random.unit(90 + i, k) - 0.5) * 0.01);
    };
    // The processor's answer, with room for that alone.
    const small = try itemOf(8, 20);
    try m.prepare(&S.memory, 64, 20, false, false);
    var from = card.now();
    const want = try S.memory.take(f32, small.x.len);
    @memcpy(want, try m.see(&small, &.{}));
    print("the processor: {d} ms\n", .{ms(from)});

    const words = 100;
    try m.prepareStart(&S.memory, tokens * tokens, words);
    const e = &S.engine;
    try e.init(&S.memory, m, .{ .tokens = tokens * tokens, .words = words, .bits = bits });
    try c.open();
    const room = try c.free() -| (512 << 20);
    print("{s}, {d} MB free; all blocks on it would need {d} MB\n", .{ c.name, try c.free() >> 20, e.d.used >> 20 });
    if (away) |x| try e.putAway(x) else _ = try e.fit(room);
    print("{d} blocks wait in RAM, {d} MB; {d} MB on the card\n", .{ e.plan.away, e.ramBytes() >> 20, e.d.used >> 20 });
    if (e.d.used > room) {
        print("that is more than there is\n", .{});
        return false;
    }
    from = card.now();
    const bytes = e.ramBytes();
    const ram: []u8 = if (bytes == 0) &.{} else c.pin(bytes) orelse return error.NotEnoughMemory;
    try e.fill(try c.load(e.d.used), ram);
    const states = try S.memory.take(train.optimizer.State, m.params.len);
    for (states, m.params) |*x, *p| x.* = try .init(.eight, &S.memory, p.w.len);
    try e.push(states);
    print("loaded in {d} ms\n", .{ms(from)});

    const got = try e.see(&small, &.{});
    var off: f64 = 0;
    var all: f64 = 0;
    for (got, want) |a, b| {
        off += (@as(f64, a) - b) * (@as(f64, a) - b);
        all += @as(f64, b) * b;
    }
    const part = @sqrt(off / all);
    const limit: f64 = if (bits == .four) 0.5 else 0.05;
    print("off from the processor by {e:.1} of its length (limit {e:.0})\n", .{ part, limit });
    var good = part < limit;

    const item = try itemOf(tokens, words);
    const pulls = try S.memory.take(f32, item.x.len);
    for (pulls, 0..) |*v, i| v.* = @floatCast((train.random.unit(3, i) - 0.5) * 1e-4);
    const gauge = card.Gauge.open(c);
    var first: f64 = 0;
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
