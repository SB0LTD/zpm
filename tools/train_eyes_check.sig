//! Compares teaching Qwen3.5 with pictures against transformers, stage by
//! stage:
//!
//!   python tools/train_eyes_reference.py OUT [MODEL]
//!   train_eyes_check OUT [MODEL|-] [card]
//!
//! With `card` the layers of the words run on the graphics card afterwards
//! once more, in 16 bits, and are compared with the same reference.
//!
//! What the eyes make after each block, the places of the tokens, what each
//! layer of the words makes, the loss, and the gradients of all adapters. The
//! line ends with PASS only when all that the reference holds was compared.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = train.model;
const load = train.load;
const eyes = train.eyes;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var loaded: load.Loaded = .{};
    var earlier: load.Earlier = .{};
    var reference: load.Weights = .{};
    var room: [3][2048]u8 = undefined;
    var card: train.card.Card = .{};
    var engine: train.card_model.Engine = undefined;
};
var compared: usize = 0;
var good = true;

pub fn main(init: std.process.Init) u8 {
    run(init) catch |e| {
        print("{t}: {s} {s} {s}\n", .{ e, S.loaded.why, train.files.trouble, if (S.card.context == null) "" else S.card.trouble() });
        good = false;
    };
    S.card.close();
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn numbers(name: []const u8) ![]f32 {
    const v = S.reference.index[0].view(name) orelse {
        print("the reference has no {s}\n", .{name});
        return error.WeightMissing;
    };
    const out = try S.memory.take(f32, v.data.len / 4);
    @memcpy(std.mem.sliceAsBytes(out), v.data[0 .. out.len * 4]);
    return out;
}
fn whole(x: f32) u32 {
    return @intFromFloat(x);
}
/// `limit`: how far off the numbers may be, as a share of their length.
fn stage(name: []const u8, got: []const f32, limit: f64) !void {
    const want = try numbers(name);
    if (want.len != got.len or want.len == 0) {
        print("{s}: {d} numbers, not {d}\n", .{ name, got.len, want.len });
        return error.WeightShape;
    }
    var off: f64 = 0;
    var all: f64 = 0;
    for (got, want) |a, b| {
        off += (@as(f64, a) - b) * (@as(f64, a) - b);
        all += @as(f64, b) * b;
    }
    const share = @sqrt(off / all);
    const right = all > 0 and share <= limit;
    compared += 1;
    if (!right or std.mem.startsWith(u8, name, "stage.")) print("{s}{s}: off by {e:.1}, limit {e:.0}\n", .{ if (right) "" else "WRONG ", name, share, limit });
    good = good and right;
}
fn named(b: *[200]u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(b, f, args) catch unreachable;
}

fn run(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var paths: [3][]const u8 = .{ "", "", "" };
    for (&paths, &S.room) |*p, *to| {
        const arg = try argv.next() orelse break;
        if (arg.len > to.len) return error.WrongArguments;
        @memcpy(to[0..arg.len], arg);
        p.* = to[0..arg.len];
    }
    const on_card = std.mem.eql(u8, paths[2], "card");
    if (paths[0].len == 0 or (paths[2].len > 0 and !on_card)) return error.WrongArguments;
    try S.pool.start(12);
    defer S.pool.stop();
    defer S.memory.close();
    defer S.loaded.close();
    var names: [3][2100]u8 = undefined;
    const folder = if (paths[1].len > 0 and !std.mem.eql(u8, paths[1], "-")) paths[1] else try train.files.join(&names[0], paths[0], "model");
    try S.reference.open(&S.memory, try train.files.join(&names[1], paths[0], "reference"));
    defer S.reference.close();
    try S.earlier.open(&S.memory, try train.files.join(&names[2], paths[0], "adapter"), &S.loaded.why);
    defer S.earlier.close();

    const tokens = try S.memory.take(u32, (try numbers("tokens")).len);
    for (tokens, try numbers("tokens")) |*o, x| o.* = whole(x);
    const targets = try S.memory.take(i32, tokens.len);
    for (targets, try numbers("targets")) |*o, x| o.* = @intFromFloat(x);
    const table = try numbers("pictures");
    const pictures = try S.memory.take(model.Picture, table.len / 3);
    var most: usize = 0;
    for (pictures, 0..) |*p, i| {
        var b: [200]u8 = undefined;
        const from = try numbers(named(&b, "dots.{d}", .{i}));
        const dots = try S.memory.take(u8, from.len);
        for (dots, from) |*o, x| o.* = @intFromFloat(x);
        p.* = .{ .at = whole(table[i * 3]), .high = whole(table[i * 3 + 1]), .wide = whole(table[i * 3 + 2]), .dots = dots };
        most = @max(most, p.high * p.wide);
    }
    if (pictures.len == 0) return error.WeightMissing;

    const l = &S.loaded;
    try l.open(&S.memory, &S.pool, folder, .{ .adapter = S.earlier.adapter, .earlier = &S.earlier, .states = true, .squares = most });
    try l.here();
    const m = &l.model;
    const s = &m.shape;
    const e = m.eyes.?;
    try m.prepare(&S.memory, tokens.len, .on, true, false);
    m.renew();

    var b: [200]u8 = undefined;
    // All pictures in one, as the reference has them.
    const w = e.shape.width;
    var squares: usize = 0;
    for (pictures) |*p| squares += p.high * p.wide;
    const blocks = try S.memory.take([]f32, s.layers + e.shape.layers);
    for (blocks[0..e.shape.layers]) |*x| x.* = try S.memory.take(f32, squares * w);
    const out = try S.memory.take(f32, squares / 4 * s.width);
    var at: usize = 0;
    for (pictures) |*p| {
        const n = p.high * p.wide;
        e.look(m, p, out[at / 4 * s.width ..][0 .. n / 4 * s.width]);
        for (blocks[0..e.shape.layers], e.between[1..]) |to, from| @memcpy(to[at * w ..][0 .. n * w], from[0 .. n * w]);
        at += n;
    }
    for (blocks[0..e.shape.layers], 0..) |x, i| try stage(named(&b, "stage.eyes.{d}", .{i}), x, 1e-4);
    try stage("stage.eyes.out", out, 1e-4);

    const axes = try S.memory.take([3]u32, tokens.len);
    const segments = [_]model.Segment{.{ .start = 0, .end = @intCast(tokens.len) }};
    eyes.axes(&segments, pictures, axes);
    const flat = try S.memory.take(f32, tokens.len * 3);
    for (axes, 0..) |x, i| for (x, flat[i * 3 ..][0..3]) |v, *o| {
        o.* = @floatFromInt(v);
    };
    try stage("stage.places", flat, 0);

    const line: model.Line = .{ .tokens = tokens, .segments = &segments, .targets = targets, .axes = axes, .pictures = pictures };
    for (m.params) |*p| @memset(p.g, 0);
    const loss: f32 = @floatCast(try m.train(&line, &.{ .scale = 1 }));
    for (m.between[1..], 0..) |x, i| try stage(named(&b, "stage.layer.{d}", .{i}), x[0 .. tokens.len * s.width], 3e-4);
    try stage("stage.loss", &.{loss}, 1e-4);
    for (m.params) |*p| try stage(named(&b, "grad.{s}", .{p.name}), p.g, 3e-3);

    var held: usize = 0;
    for (S.reference.index[0].tensors) |*t| held += @intFromBool(std.mem.startsWith(u8, t.name, "stage.") or std.mem.startsWith(u8, t.name, "grad."));
    print("{d} of {d} compared, {d} of them gradients\n", .{ compared, held, m.params.len });
    if (compared == 0 or compared != held or m.params.len == 0) good = false;
    if (on_card) try again(m, &line);
}
/// How far `got` is from the reference: the squares of what is off, and of
/// what is right.
fn apart(name: []const u8, got: []const f32) ![2]f64 {
    const want = try numbers(name);
    if (want.len != got.len or want.len == 0) return error.WeightShape;
    var out: [2]f64 = @splat(0);
    for (got, want) |a, b| {
        out[0] += (@as(f64, a) - b) * (@as(f64, a) - b);
        out[1] += @as(f64, b) * b;
    }
    return out;
}
fn say(name: []const u8, x: [2]f64, limit: f64, always: bool) void {
    const share = @sqrt(x[0] / x[1]);
    const right = x[1] > 0 and share <= limit;
    if (!right or always) print("{s}card {s}: off by {e:.1}, limit {e:.1}\n", .{ if (right) "" else "WRONG ", name, share, limit });
    good = good and right;
}
/// How far 16 bits may be off, for each layer, the loss, the gradients of one
/// adapter and those of all together.
const Limits = struct { layer: f64, loss: f64, one: f64, all: f64 };
/// Measured on 2026-12-27: transformers with the model in bf16 (adapters and
/// loss in 32 bits) against itself in 32 bits, on the same line. The limits
/// lie below that, and above what this card gave.
///
///                      layers            loss     one   all gradients
/// Qwen3.5-0.8B         3.4e-2 to 5.7e-2  7.0e-4   1.0   3.7e-1
///   here               up to 3.1e-2      5.1e-4         5.0e-2
/// the made-up model    2.2e-2 to 9.1e-2  3.5e-3   2.4   1.8
///   here               up to 2.4e-2                     2.3e-1
const of_real: Limits = .{ .layer = 5e-2, .loss = 7e-4, .one = 0.25, .all = 1e-1 };
const of_made_up: Limits = .{ .layer = 5e-2, .loss = 3.5e-3, .one = 1, .all = 5e-1 };

/// The same line on the card.
fn again(m: *model.Model(f32), line: *const model.Line) !void {
    const e = &S.engine;
    const n = line.tokens.len;
    const s = &m.shape;
    // The made-up one has a few layers only.
    const limits = if (s.layers >= 24) of_real else of_made_up;
    if (train.card_model.refusal(s, n, false)) |why| {
        print("the card does not take it: {s}\n", .{why});
        good = false;
        return;
    }
    try S.card.open();
    try e.init(&S.memory, m, .{ .most = n, .dropout = false, .states = .full });
    print("{s}: {d} MB\n", .{ S.card.name, e.d.used >> 20 });
    try e.fill(try S.card.load(e.d.used), &.{});
    const states = try S.memory.take(train.optimizer.State, m.params.len);
    for (states, m.params) |*x, *p| x.* = try .init(.full, &S.memory, p.w.len);
    try e.push(states);
    try e.renew();
    try e.forget();
    const loss: f32 = @floatCast(try e.train(line, &.{ .scale = 1 }));
    var b: [200]u8 = undefined;
    var count: usize = 0;
    const x = try S.memory.take(f32, n * s.width);
    for (e.between[1..], 0..) |at, i| {
        try e.d.get(std.mem.sliceAsBytes(x), at);
        const name = named(&b, "stage.layer.{d}", .{i});
        say(name, try apart(name, x), limits.layer, true);
        count += 1;
    }
    say("stage.loss", try apart("stage.loss", &.{loss}), limits.loss, true);
    var all: [2]f64 = @splat(0);
    for (m.params, 0..) |*p, i| {
        const g = try S.memory.take(f32, p.w.len);
        try e.gradient(i, g);
        const name = named(&b, "grad.{s}", .{p.name});
        const own = try apart(name, g);
        for (&all, own) |*o, v| o.* += v;
        say(name, own, limits.one, false);
        count += 1;
    }
    say("all gradients together", all, limits.all, true);
    print("card: {d} of {d} compared\n", .{ count, s.layers + m.params.len });
    if (count == 0 or count != s.layers + m.params.len) good = false;
}
