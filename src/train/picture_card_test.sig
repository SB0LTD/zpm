//! The picture model's passes on the card against the processor's, which are
//! proved by differences. The tests let the processor play the card;
//! tools/train_picture_card_check.sig runs the same on a card.
const std = @import("std");
const card_test = @import("card_test.sig");
const kernels = @import("card_kernels.sig");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const optimizer = @import("optimizer.sig");
const picture_card = @import("picture_card.sig");
const picture_flow = @import("picture_flow.sig");
const picture_model = @import("picture_model.sig");
const picture_model_test = @import("picture_model_test.sig");
const random = @import("random.sig");
const Bench = card_test.Bench;
const Bits = picture_card.Bits;
const Engine = picture_card.Engine;
const Host = picture_model.Model(f32);
const Which = picture_model_test.Which;

/// Its feed-forward half has a width that is not packed.
const small = picture_model_test.tiny;
const packs = blk: {
    var s = small;
    s.inner = 96;
    break :blk s;
};
/// All of its lines end with a block of 256.
const sixes = blk: {
    var s = small;
    s.width = 256;
    s.inner = 512;
    s.axes = .{ 32, 48, 48 };
    s.refiners = 1;
    s.main = 1;
    break :blk s;
};
/// The heads of the real model.
const wide = blk: {
    var s = small;
    s.width = 256;
    s.inner = 320;
    s.axes = .{ 32, 48, 48 };
    s.refiners = 1;
    s.main = 1;
    break :blk s;
};
const bare = blk: {
    var s = packs;
    s.refiners = 0;
    break :blk s;
};

const Own = struct {
    var made: picture_model_test.Build(f32) = undefined;
    var engine: Engine = undefined;
};

pub fn models(b: *Bench) !void {
    try eight(b);
    try six(b);
    try whole(b, "16 bits", small, .all, .{}, .{ .tokens = 6, .words = 4, .bits = .sixteen });
    try whole(b, "8 bits", packs, .all, .{}, .{ .tokens = 6, .words = 4 });
    try whole(b, "4 bits, blocks in RAM", packs, .all, .{}, .{ .tokens = 6, .words = 4, .bits = .four, .away = 4, .ahead = 1 });
    try whole(b, "6 bits", sixes, .all, .{}, .{ .tokens = 6, .words = 4, .bits = .six });
    try whole(b, "6 and 8 bits, as the file has them", sixes, .all, .{}, .{ .tokens = 6, .words = 4, .bits = .own });
    try whole(b, "the same, blocks in RAM", sixes, .all, .{}, .{ .tokens = 6, .words = 4, .bits = .own, .away = 2, .ahead = 1 });
    try whole(b, "dropout", packs, .main, .{ .dropout = 0.3, .key = 8 }, .{ .tokens = 6, .words = 4, .dropout = true });
    try whole(b, "only the caption's blocks", packs, .caption, .{}, .{ .tokens = 6, .words = 4 });
    try whole(b, "no blocks of their own", bare, .all, .{}, .{ .tokens = 6, .words = 4 });
    try whole(b, "heads of 128", wide, .all, .{}, .{ .tokens = 6, .words = 4 });
    try waiting(b);
    try steps(b);
}

/// Weights of 8 bits are packed near what they were, and read back exactly.
fn eight(b: *Bench) !void {
    const rows = 3;
    const cols = 64;
    const x = try b.memory.take(f32, rows * cols);
    for (x, 0..) |*v, i| v.* = @floatCast((random.unit(1, i) - 0.5) * 0.1 * @as(f64, @floatFromInt(i / 32)));
    const size = Bits.eight.rowBytes(cols);
    const bytes = try b.memory.take(u8, rows * size);
    if (!picture_card.pack(.eight, b.pool, .of(x.ptr, cols), rows, cols, bytes)) return error.NotANumber;
    const want = try b.memory.take(f32, x.len);
    for (0..rows) |r| unpack(.eight, bytes[r * size ..][0..size], want[r * cols ..][0..cols]);
    for (0..x.len / 32) |k| {
        var top: f32 = 0;
        for (x[k * 32 ..][0..32]) |v| top = @max(top, @abs(v));
        for (x[k * 32 ..][0..32], want[k * 32 ..][0..32]) |v, o| if (@abs(v - o) > top * (0.5 / 127.0 + 1e-3)) return error.OtherResult;
    }
    const mark = b.d.used;
    defer b.d.used = mark;
    const from = try b.d.take(bytes.len);
    const to = try b.d.take(x.len * 2);
    try b.d.put(from, bytes);
    try b.d.run(.widen_8, x.len / 8, kernels.args(.{ from, to }, .{}, .{}));
    const halves = try b.memory.take(u16, x.len);
    try b.d.get(std.mem.sliceAsBytes(halves), to);
    const got = try b.memory.take(f32, x.len);
    for (got, halves, want) |*g, h, *w| {
        g.* = kernels.fromBrain(h);
        w.* = kernels.fromBrain(kernels.toBrain(w.*));
    }
    try b.compare("weights of 8 bits", got, want, 0);
    // What is no number is found.
    x[70] = std.math.nan(f32);
    if (picture_card.pack(.eight, b.pool, .of(x.ptr, cols), rows, cols, bytes)) return error.OtherResult;
}
/// Rows of 6 bits are the file's own bytes, and are read as the file is.
fn six(b: *Bench) !void {
    const rows = 5;
    const cols = 512;
    const x = try b.memory.take(f32, rows * cols);
    for (x, 0..) |*v, i| v.* = @floatCast((random.unit(6, i) - 0.5) * 0.1 * @as(f64, @floatFromInt((i / 64) % 5)));
    const size = Bits.six.rowBytes(cols);
    const own = try b.memory.take(u8, rows * size);
    if (!picture_card.pack(.six, b.pool, .of(x.ptr, cols), rows, cols, own)) return error.NotANumber;
    // From the second row of a file on.
    const n = (rows - 1) * cols;
    const bytes = try b.memory.take(u8, (rows - 1) * size);
    if (!picture_card.pack(.six, b.pool, .{ .ptr = own.ptr, .stride = cols, .kind = .boxed, .type = .q6_k, .above = 1 }, rows - 1, cols, bytes)) return error.NotANumber;
    if (!std.mem.eql(u8, bytes, own[size..])) return error.OtherResult;
    const want = try b.memory.take(f32, n);
    for (0..rows - 1) |r| unpack(.six, bytes[r * size ..][0..size], want[r * cols ..][0..cols]);
    const mark = b.d.used;
    defer b.d.used = mark;
    const from = try b.d.take(bytes.len);
    const to = try b.d.take(n * 2);
    try b.d.put(from, bytes);
    try b.d.run(.widen_6, n / 8, kernels.args(.{ from, to }, .{}, .{}));
    const halves = try b.memory.take(u16, n);
    try b.d.get(std.mem.sliceAsBytes(halves), to);
    const got = try b.memory.take(f32, n);
    for (got, halves, want) |*g, h, *w| {
        g.* = kernels.fromBrain(h);
        w.* = kernels.fromBrain(kernels.toBrain(w.*));
    }
    try b.compare("weights of 6 bits", got, want, 0);
}
fn unpack(bits: Bits, bytes: []const u8, out: []f32) void {
    if (bits == .four or bits == .six) return model.unpackRow(if (bits == .four) .q4_0 else .q6_k, bytes, out);
    for (0..out.len / 32) |k| {
        const block = bytes[k * 34 ..][0..34];
        const scale: f32 = @as(f16, @bitCast(std.mem.readInt(u16, block[0..2], .little)));
        for (out[k * 32 ..][0..32], block[2..]) |*o, code| o.* = @as(f32, @floatFromInt(@as(i8, @bitCast(code)))) * scale;
    }
}
fn rowOf(x: *const Host.Linear, row: usize) []f32 {
    const first: [*]f32 = @ptrCast(@alignCast(@constCast(x.weight.ptr)));
    return first[x.weight.lineOf(row) * x.weight.stride ..][0..x.in];
}

/// A model whose stored weights are, on the processor, those that the card
/// has; both are ready.
fn make(b: *Bench, shape: picture_model.Shape, which: Which, plan: picture_card.Plan) ![]optimizer.State {
    try Own.made.make(shape, which, plan.dropout);
    const m = &Own.made.m;
    const bytes = try b.memory.take(u8, 1024);
    // A file with matrices of both kinds; the processor gets its numbers.
    const real = try b.memory.take([picture_model.module_count]matrix.Rows(f32), m.blocks.len);
    var count: usize = 0;
    for (m.blocks, real) |*block, *all| for (&block.linear, all) |*x, *own| {
        own.* = x.weight;
        if (plan.bits != .own or x.in % 256 != 0) continue;
        count += 1;
        const its: Bits = if (count % 2 == 0) .six else .eight;
        const size = its.rowBytes(x.in);
        const file = try b.memory.take(u8, x.out * size);
        if (!picture_card.pack(its, b.pool, x.weight, x.out, x.in, file)) return error.NotANumber;
        for (0..x.out) |r| unpack(its, file[r * size ..][0..size], rowOf(x, r));
        x.weight = .{ .ptr = file.ptr, .stride = x.in, .kind = .boxed, .type = if (its == .six) .q6_k else .q8_0 };
    };
    for (m.blocks) |*block| for (&block.linear) |*x| {
        if (x.weight.kind == .boxed) continue;
        if (plan.bits == .sixteen or x.in % @as(usize, if (plan.bits == .six) 256 else 32) != 0) continue;
        const bits: Bits = if (plan.bits == .own) .eight else plan.bits;
        const size = bits.rowBytes(x.in);
        for (0..x.out) |r| {
            var from = x.weight;
            from.above += r;
            if (!picture_card.pack(bits, b.pool, from, 1, x.in, bytes[0..size])) return error.NotANumber;
            unpack(bits, bytes[0..size], rowOf(x, r));
        }
    };
    const states = try b.memory.take(optimizer.State, m.params.len);
    for (states, 0..) |*s, i| s.* = try .init(plan.states, b.memory, m.params[i].w.len);
    try load(b, plan, states);
    for (m.blocks, real) |*block, *all| for (&block.linear, all) |*x, own| {
        x.weight = own;
    };
    for (m.blocks) |*block| for (&block.linear) |*x| for (0..x.out) |r| {
        for (rowOf(x, r)) |*w| w.* = kernels.fromBrain(kernels.toBrain(w.*));
    };
    return states;
}
fn load(b: *Bench, plan: picture_card.Plan, states: []const optimizer.State) !void {
    const e = &Own.engine;
    try e.init(b.memory, &Own.made.m, plan);
    const bytes = e.d.used;
    try e.fill(.{ .kind = b.d.kind, .base = try b.d.take(bytes), .size = bytes }, try b.memory.take(u8, e.ramBytes()));
    try e.push(states);
}
fn open() !void {
    Own.made = .{};
    try Own.made.pool.start(3);
}
fn close() void {
    Own.made.memory.close();
    Own.made.pool.stop();
}

fn whole(b: *Bench, name: []const u8, shape: picture_model.Shape, which: Which, how: picture_model.How, given: picture_card.Plan) !void {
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
    if (b.print) std.debug.print("  a picture model, {s}: {d} MB\n", .{ name, e.d.used >> 20 });
    try b.compare("  what it says", got, want, 0.02);
    const pulls = try b.memory.take(f32, got.len);
    for (pulls, 0..) |*x, i| x.* = @floatCast(random.unit(5, i) - 0.5);
    const Again = struct {
        item: *const Host.Item,
        how: *const picture_model.How,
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

/// Where blocks and the optimizer's memories wait changes no bit.
fn waiting(b: *Bench) !void {
    var first: ?u64 = null;
    for ([_]usize{ 0, 1, 6, 6 }, [_]usize{ 2, 2, 0, 2 }, [_]bool{ false, true, false, true }) |away, ahead, states_away| {
        const mark = b.d.used;
        defer b.d.used = mark;
        try open();
        defer close();
        const plan: picture_card.Plan = .{ .tokens = 6, .words = 4, .away = away, .ahead = ahead, .states_away = states_away };
        const states = try make(b, packs, .all, plan);
        const e = &Own.engine;
        const item = Own.made.item();
        var h = std.hash.Wyhash.init(0);
        for (1..4) |step| {
            try e.forget();
            const got = try e.see(&item, &.{});
            h.update(std.mem.sliceAsBytes(got));
            const pulls = try b.memory.take(f32, got.len);
            for (pulls, 0..) |*x, i| x.* = @floatCast(random.unit(5, i) - 0.5);
            try e.learn(pulls, &.{});
            for (0..Own.made.m.params.len) |i| try e.update(i, &.{ .step = step, .rate = 0.01, .decay = 0.1, .beta1 = 0.9, .beta2 = 0.99, .seed = 3 });
        }
        try e.pull(states);
        for (Own.made.m.params, states) |*p, *s| {
            h.update(std.mem.sliceAsBytes(p.w));
            h.update(s.room);
        }
        const sum = h.final();
        if (first) |f| {
            if (f != sum) return error.OtherResult;
        } else first = sum;
    }
    if (b.print) std.debug.print("  blocks and memories in RAM: the same bits\n", .{});
}

/// Some steps of a run, beside the processor's.
fn steps(b: *Bench) !void {
    const mark = b.d.used;
    defer b.d.used = mark;
    try open();
    defer close();
    const states = try make(b, packs, .all, .{ .tokens = 6, .words = 4, .states = .full });
    const m = &Own.made.m;
    const e = &Own.engine;
    const item = Own.made.item();
    var flow = try picture_flow.Flow(f32).init(b.memory, item.high * item.wide, m.shape.patch, 0);
    const look: picture_flow.Look = .{ .high = item.high, .wide = item.wide, .picture = item.x, .words = item.words, .level = 0.5, .key = 3 };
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
    if (b.print) std.debug.print("  the loss goes from {d:.4} to {d:.4} here, to {d:.4} on the card\n", .{ here[0], here[11], there[11] });
    try b.compare("the losses of 12 steps", &there, &here, 0.02);
    if (!(there[11] < there[0])) return error.NothingLearned;
}

test "picture card: passes, gradients and steps" {
    try card_test.played(models);
}
