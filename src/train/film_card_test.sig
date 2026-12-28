//! The film model's passes on the card against the processor's, which are
//! proved by differences. The tests let the processor play the card.
const std = @import("std");
const card_test = @import("card_test.sig");
const kernels = @import("card_kernels.sig");
const optimizer = @import("optimizer.sig");
const film_card = @import("film_card.sig");
const film_model = @import("film_model.sig");
const film_model_test = @import("film_model_test.sig");
const picture_flow = @import("picture_flow.sig");
const random = @import("random.sig");
const Bench = card_test.Bench;
const Engine = film_card.Engine;
const Host = film_model.Model(f32);
const Which = film_model_test.Which;

const small = film_model_test.tiny;
/// The heads of the real model, and one chunk of the clip for every caption.
const wide = blk: {
    var s = small;
    s.width = 256;
    s.axes = .{ 44, 42, 42 };
    s.words = 8;
    s.layers = 1;
    break :blk s;
};

const Own = struct {
    var made: film_model_test.Build(f32) = undefined;
    var engine: Engine = undefined;
};

pub fn models(b: *Bench) !void {
    const n = film_model_test.tokens;
    try whole(b, "16 bits", small, .all, .{}, .{ .tokens = n, .bits = .sixteen });
    try whole(b, "blocks in RAM", small, .all, .{}, .{ .tokens = n, .bits = .sixteen, .away = 2, .ahead = 1 });
    try whole(b, "dropout", small, .look, .{ .dropout = 0.3, .key = 8 }, .{ .tokens = n, .bits = .sixteen, .dropout = true });
    try whole(b, "only what is asked of the caption", small, .caption_of_last, .{}, .{ .tokens = n, .bits = .sixteen });
    try whole(b, "heads of 128", wide, .all, .{}, .{ .tokens = n, .bits = .sixteen });
    try steps(b);
}

/// A model whose stored weights are, on the processor, those that the card
/// has; both are ready.
fn make(b: *Bench, shape: film_model.Shape, which: Which, plan: film_card.Plan) ![]optimizer.State {
    try Own.made.make(shape, which, plan.dropout);
    const m = &Own.made.m;
    for (m.blocks) |*block| for (&block.linear) |*x| {
        const all: [*]f32 = @ptrCast(@alignCast(@constCast(x.weight.ptr)));
        for (all[0 .. x.out * x.in]) |*w| w.* = kernels.fromBrain(kernels.toBrain(w.*));
    };
    const states = try b.memory.take(optimizer.State, m.params.len);
    for (states, 0..) |*s, i| s.* = try .init(plan.states, b.memory, m.params[i].w.len);
    const e = &Own.engine;
    try e.init(b.memory, m, plan);
    const bytes = e.d.used;
    try e.fill(.{ .kind = b.d.kind, .base = try b.d.take(bytes), .size = bytes }, try b.memory.take(u8, e.ramBytes()));
    try e.push(states);
    return states;
}
fn open() !void {
    Own.made = .{};
    try Own.made.pool.start(3);
}
fn close() void {
    Own.made.memory.close();
    Own.made.pool.stop();
}

fn whole(b: *Bench, name: []const u8, shape: film_model.Shape, which: Which, how: film_model.How, given: film_card.Plan) !void {
    var plan = given;
    plan.states = .full;
    const mark = b.d.used;
    defer b.d.used = mark;
    try open();
    defer close();
    const states = try make(b, shape, which, plan);
    const m = &Own.made.m;
    const e = &Own.engine;
    const item = Own.made.item();
    const got = try b.memory.take(f32, item.x.len);
    const want = try b.memory.take(f32, item.x.len);
    @memcpy(got, try e.see(&item, &how));
    @memcpy(want, try m.see(&item, &how));
    if (b.print) std.debug.print("  a film model, {s}: {d} MB\n", .{ name, e.d.used >> 20 });
    try b.compare("  what it says", got, want, 0.02);
    const pulls = try b.memory.take(f32, got.len);
    for (pulls, 0..) |*x, i| x.* = @floatCast(random.unit(5, i) - 0.5);
    const Again = struct {
        item: *const Host.Item,
        how: *const film_model.How,
        pulls: []const f32,
        pub fn run(a: *const @This()) !void {
            _ = try Own.made.m.see(a.item, a.how);
            try Own.made.m.learn(a.pulls, a.how);
        }
    };
    const again: Again = .{ .item = &item, .how = &how, .pulls = pulls };
    for (m.params) |*p| @memset(p.g, 0);
    try m.learn(pulls, &how);
    // The host's part of the model was used in between.
    _ = try e.see(&item, &how);
    try e.learn(pulls, &how);
    const first = try b.memory.take(f32, m.params[0].w.len);
    @memcpy(first, m.params[0].w);
    try b.gradients(name, m.params, e, &again);
    // There and back: the first step moves each number by the rate.
    try e.update(0, &.{ .step = 1, .rate = 0.01, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 });
    try e.pull(states);
    var most: f64 = 0;
    for (first, m.params[0].w) |x, y| most = @max(most, @abs(x - y));
    if (most < 0.0099 or most > 0.0101) {
        std.debug.print("  {s}: the first step went {d:.5}, not 0.01: WRONG\n", .{ name, most });
        b.failed = true;
    }
}

/// Some steps of a run, beside the processor's.
fn steps(b: *Bench) !void {
    const mark = b.d.used;
    defer b.d.used = mark;
    try open();
    defer close();
    const states = try make(b, small, .all, .{ .tokens = film_model_test.tokens, .bits = .sixteen, .states = .full });
    const m = &Own.made.m;
    const e = &Own.engine;
    const item = Own.made.item();
    var flow = try picture_flow.Flow(f32).init(b.memory, film_model_test.tokens, m.shape.patch(), 0);
    const look: picture_flow.Look = .{ .frames = item.frames, .high = item.high, .wide = item.wide, .picture = item.x, .words = item.words, .level = 0.5, .key = 3 };
    var here: [12]f32 = undefined;
    var there: [12]f32 = undefined;
    for (&here, &there, 1..) |*x, *y, step| {
        const how: optimizer.How = .{ .step = step, .rate = 0.01, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 };
        for (m.params) |*p| @memset(p.g, 0);
        x.* = @floatCast(try flow.pass(m, &look, 1, &.{}));
        try e.forget();
        y.* = @floatCast(try flow.pass(e, &look, 1, &.{}));
        for (m.params, states, 0..) |*p, *s, i| {
            s.update(b.pool, p.w, p.g, &how, i);
            try e.update(i, &how);
        }
    }
    try b.compare("the losses of 12 steps on a clip", &there, &here, 0.02);
    if (!(there[11] < there[0])) return error.NothingLearned;
}

test "film card: passes, gradients and steps" {
    try card_test.played(models);
}
