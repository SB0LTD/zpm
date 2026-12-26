//! Compares the picture model of the training engine with that of the image
//! engine, on the real file, both on the processor and in f32:
//!
//!   train_picture_model_check TRANSFORMER.gguf
//!
//! One look at a picture of 128 by 128 pixels of noise. Then the gradients of
//! new adapters: a step along them must change the result by as much as they
//! say. Needs no card, about 8 GB of memory. Ends with PASS or FAIL.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const print = std.debug.print;
const Transformer = gen.transformer.Transformer;

const high = 8;
const wide = 8;
const count = 20;
const patch = gen.transformer.patch;
const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var theirs: Transformer = .{};
    var now: Transformer.Time = .{};
    var ours: train.model.Model(f32) = undefined;
    var path: [2048]u8 = undefined;
    var x: [high * wide * patch]f32 = undefined;
    var words: [count * gen.text.width]f32 = undefined;
    var out: [high * wide * patch]f32 = undefined;
    var pull: [high * wide * patch]f32 = undefined;
};

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s}; {s}\n", .{ e, gen.weights.misfit, train.files.trouble });
        break :blk false;
    };
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn since(from: u64) u64 {
    return (gen.device.now() - from) / 1_000_000;
}
fn along(item: *const train.model.Model(f32).Item) !f64 {
    var sum: f64 = 0;
    for (try S.ours.see(item, &.{}), S.pull) |a, b| sum += @as(f64, a) * b;
    return sum;
}
fn run(init: std.process.Init) !bool {
    var buffer: [4096]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    const arg = try argv.next() orelse return error.WrongArguments;
    if (arg.len > S.path.len) return error.WrongArguments;
    @memcpy(S.path[0..arg.len], arg);
    try S.pool.start(12);
    defer S.pool.stop();
    defer S.memory.close();
    var map = try train.files.Map.open(S.path[0..arg.len]);
    defer map.close();
    for (&S.x, 0..) |*v, i| v.* = @floatCast(train.random.unit(1, i) * 4 - 2);
    for (&S.words, 0..) |*v, i| v.* = @floatCast(train.random.unit(2, i) * 4 - 2);
    for (&S.pull, 0..) |*v, i| v.* = @floatCast(train.random.unit(3, i) * 2 - 1);
    const time = 0.3;

    try S.theirs.open(map.bytes);
    {
        const from = gen.device.now();
        const room = try gen.System.take(3 << 30);
        defer gen.System.give(room);
        var d: gen.device.Device = .onProcessor(&S.pool, room);
        try S.theirs.place(&d);
        try S.theirs.time(&S.pool, time, &S.now);
        const shape: Transformer.Shape = .{ .high = high, .wide = wide, .words = count };
        const turned = try Transformer.turns(&d, shape);
        const said = try d.take(S.words.len * 4);
        try d.put(said, std.mem.sliceAsBytes(&S.words));
        const ready = try d.take(gen.transformer.padded(count) * gen.transformer.width * 4);
        try S.theirs.prompt(&d, said, shape, turned, ready);
        try S.theirs.step(&d, &S.x, shape, &S.now, turned, ready, null, &S.out);
        print("the image engine: {d} ms\n", .{since(from)});
    }

    S.ours = .{ .shape = .{}, .pool = &S.pool, .scale = 1 };
    const m = &S.ours;
    try train.load.fromGguf(m, &S.memory, &S.theirs.file);
    try train.load.adapters(m, &S.memory, 4, 7, .{ .forward = true, .refiners = true });
    try m.prepare(&S.memory, high * wide, count, true, false);
    const item: train.model.Model(f32).Item = .{ .high = high, .wide = wide, .x = &S.x, .words = &S.words, .time = time };
    var from = gen.device.now();
    const got = try m.see(&item, &.{});
    print("the training engine: {d} ms\n", .{since(from)});
    var off: f64 = 0;
    var all: f64 = 0;
    for (got, S.out) |a, b| {
        off += (@as(f64, a) - b) * (@as(f64, a) - b);
        all += @as(f64, b) * b;
    }
    const part = @sqrt(off / all);
    print("off by {e:.1} of its length (limit 1e-3), length {d:.3} for each number\n", .{ part, @sqrt(all / S.out.len) });
    var good = part < 1e-3;

    // Adapters that do something, so that both of their matrices learn.
    for (m.params, 0..) |*p, i| if (i % 2 == 1) for (p.w, 0..) |*w, k| {
        w.* = @floatCast((train.random.unit(90 + i, k) - 0.5) * 0.02);
    };
    from = gen.device.now();
    const middle = try along(&item);
    try m.learn(&S.pull, &.{});
    print("there and back: {d} ms\n", .{since(from)});
    var parts: [2]f64 = @splat(0);
    for (m.params, 0..) |*p, i| for (p.g) |g| {
        parts[i % 2] += @as(f64, g) * g;
    };
    const square = parts[0] + parts[1];
    print("length of the gradients: {e:.3} of A, {e:.3} of B\n", .{ @sqrt(parts[0]), @sqrt(parts[1]) });
    // So far that the result should change by a hundredth of its own size.
    const step = 0.01 * @max(@abs(middle), 1) / square;
    var ends: [2]f64 = undefined;
    for (&ends, [_]f64{ step, -2 * step }) |*end, by| {
        for (m.params) |*p| for (p.w, p.g) |*w, g| {
            w.* += @floatCast(by * g);
        };
        end.* = try along(&item);
    }
    const share = (ends[0] - ends[1]) / (2 * step * square);
    print("result {d:.4}; the gradients say {e:.2} for a step, it was {d:.4} of that (0.95 to 1.05)\n", .{ middle, step * square, share });
    if (!(share > 0.95 and share < 1.05)) good = false;
    return good;
}
