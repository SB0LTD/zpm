//! Does an adapter for a film model learn as it should? What a small made-up
//! Wan says, the loss and the gradients, against PyTorch's:
//!
//!   train_film_check FOLDER [--card]
//!   train_film_check tests            the tests of film_card_test.sig on the card
//!
//! tools/train_film_reference.py writes the folder and calls this:
//!   network.safetensors   as diffusers saves the model
//!   adapter.safetensors   with the names that a run gives
//!   case.safetensors      size [3], clip and noise [frame][high][wide][channel],
//!                         words [512][width], level [1], scale [1]
//!   wanted.safetensors    says (as clip), loss [1], a gradient by each name
const std = @import("std");
const process = @import("sig_process");
const safetensors = @import("safetensors");
const video = @import("video_gen");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const files = train.files;
const Engine = train.film_card.Engine;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var m: train.film_model.Model(f32) = undefined;
    var weights: video.files.Gguf = .{};
    var maps: [names.len]files.Map = @splat(.{});
    var infos: [names.len][256]safetensors.TensorInfo = undefined;
    var renamed: [64 << 10]u8 = undefined;
    var folder: [2048]u8 = undefined;
    var the_card: train.card.Card = .{};
    var engine: Engine = undefined;
};
const names = [_][]const u8{ "network.safetensors", "adapter.safetensors", "case.safetensors", "wanted.safetensors" };

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s}; {s}; {s}\n", .{ e, files.trouble, video.gen.weights.misfit, S.the_card.trouble() });
        break :blk false;
    };
    S.the_card.close();
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn list(f: *const safetensors.Index, name: []const u8) ![]f32 {
    const t = f.view(name) orelse return error.TensorMissing;
    const out = try S.memory.take(f32, t.info.size);
    for (out, 0..) |*o, i| o.* = try t.floatAt(i);
    return out;
}
/// How far `got` is from `want`, as a part of its length.
fn far(got: []const f32, want: []const f32) f64 {
    var off: f64 = 0;
    var all: f64 = 0;
    for (got, want) |x, y| {
        const d = @as(f64, x) - y;
        off += d * d;
        all += @as(f64, y) * y;
    }
    return @sqrt(off / @max(all, 1e-300));
}
fn run(init: std.process.Init) !bool {
    var buffer: [8192]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    const arg = try argv.next() orelse return error.WrongArguments;
    if (arg.len > S.folder.len) return error.WrongArguments;
    @memcpy(S.folder[0..arg.len], arg);
    const folder = S.folder[0..arg.len];
    const on_card = if (try argv.next()) |more| std.mem.eql(u8, more, "--card") else false;
    try S.pool.start(4);
    defer S.pool.stop();
    defer S.memory.close();
    if (std.mem.eql(u8, folder, "tests")) {
        try S.the_card.open();
        var b: train.card_test.Bench = .{ .d = try S.the_card.load(256 << 20), .memory = &S.memory, .pool = &S.pool, .print = true };
        try train.film_card_test.models(&b);
        return !b.failed;
    }
    defer for (&S.maps) |*x| x.close();
    var index: [names.len]safetensors.Index = undefined;
    for (names, &S.maps, &S.infos, &index) |name, *map, *infos, *o| {
        var b: [4096]u8 = undefined;
        map.* = try files.Map.open(try files.join(&b, folder, name));
        o.* = try safetensors.Index.parse(map.bytes, infos);
    }
    const case = &index[2];
    const wanted = &index[3];
    const m = &S.m;
    const memory = &S.memory;
    try train.film_load.open(&S.weights, S.maps[0].bytes, try memory.take(safetensors.TensorInfo, 256), &S.renamed);
    m.* = .{ .shape = try train.film_load.shapeOf(&S.weights), .pool = &S.pool };
    try train.film_load.fill(m, memory, &S.weights);
    try train.film_load.finished(m, memory, &index[1]);
    m.scale = (try list(case, "scale"))[0];

    const size = try list(case, "size");
    const frames: usize = @intFromFloat(size[0]);
    const high: usize = @intFromFloat(size[1]);
    const wide: usize = @intFromFloat(size[2]);
    const deep = m.shape.deep;
    const clip = try list(case, "clip");
    const tokens = try memory.take(f32, clip.len);
    const noise = try memory.take(f32, clip.len);
    train.film_run.toTokens(clip, frames, high, wide, deep, tokens);
    train.film_run.toTokens(try list(case, "noise"), frames, high, wide, deep, noise);
    const level: f64 = (try list(case, "level"))[0];
    const mixed = try memory.take(f32, clip.len);
    for (mixed, tokens, noise) |*o, x, y| o.* = @floatCast((1 - level) * x + level * y);
    const item: train.film_model.Model(f32).Item = .{ .frames = frames, .high = high / 2, .wide = wide / 2, .x = mixed, .words = try list(case, "words"), .time = 1 - level };
    const count = clip.len / m.shape.patch();
    try m.prepare(memory, count, true, false);
    if (on_card) {
        try S.the_card.open();
        const e = &S.engine;
        try e.init(memory, m, .{ .tokens = count, .bits = .sixteen, .away = 1, .states = .full });
        try e.fill(try S.the_card.load(e.d.used), try memory.take(u8, e.ramBytes()));
        const states = try memory.take(train.optimizer.State, m.params.len);
        for (states, m.params) |*s, *p| s.* = try .init(.full, memory, p.w.len);
        try e.push(states);
    }
    const says = if (on_card) try S.engine.see(&item, &.{}) else try m.see(&item, &.{});
    // The answer leads to the clip; diffusers' leads away from it.
    const turned = try memory.take(f32, clip.len);
    train.film_run.toTokens(try list(wanted, "says"), frames, high, wide, deep, turned);
    for (turned) |*x| x.* = -x.*;
    // The card works with 16 bits.
    const limit: f64 = if (on_card) 2e-2 else 2e-3;
    const off = far(says, turned);
    var good = off <= limit;
    print("what it says: {d:.6} of its length away\n", .{off});
    const pull = try memory.take(f32, clip.len);
    const n: f64 = @floatFromInt(clip.len);
    var loss: f64 = 0;
    for (pull, says, tokens, noise) |*d, y, x, z| {
        const by = @as(f64, y) - (@as(f64, x) - z);
        loss += by * by / n;
        d.* = @floatCast(2 * by / n);
    }
    const want: f64 = (try list(wanted, "loss"))[0];
    if (!(@abs(loss - want) <= limit * want)) good = false;
    print("loss: {d:.6} here, {d:.6} wanted\n", .{ loss, want });
    if (on_card) try S.engine.learn(pull, &.{}) else try m.learn(pull, &.{});
    if (wanted.tensors.len != m.params.len + 2) return error.OtherAdapters;
    var worst: f64 = 0;
    for (m.params, 0..) |*p, i| {
        if (on_card) try S.engine.gradient(i, p.g);
        const g = try list(wanted, p.name);
        if (g.len != p.g.len) return error.OtherShape;
        const own = far(p.g, g);
        // (a number that is none counts as wrong)
        if (!(own <= limit)) {
            print("WRONG {s}: {d:.6} of its length away\n", .{ p.name, own });
            good = false;
        }
        worst = @max(worst, own);
    }
    print("{d} gradients, the farthest {d:.6} of its length away\n", .{ m.params.len, worst });
    return good;
}
