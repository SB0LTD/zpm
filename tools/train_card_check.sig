//! Tries the training kernels on the graphics card:
//!
//!   train_card_check operators          each kernel against the processor
//!   train_card_check models             whole passes against the processor
//!   train_card_check cards              every way to share a model out over
//!       cards against one card; without 6 of them, one counts as several
//!   train_card_check speed SIZE CONTEXT [LINES|parts|LINES+LAYERS]
//!   train_card_check products ROWS COLUMNS INNER  how fast the products are
//!       with +LAYERS so many layers wait in RAM, else as few as must; with
//!       an i at the end the inputs of the layers wait there as well
//!   train_card_check size SIZE CONTEXT        the memory only, without a card
//!
//! `speed` trains adapters on a model of made-up weights, SIZE one of 135m,
//! 1b, 3b, 4b, 8b, qwen3.5 (that of 0.8b), and says how fast it goes and what memory it takes; the
//! same line twice must give the same numbers. `parts` adds the time of each
//! kernel, which makes the whole slower. Ends with PASS or FAIL.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = train.model;
const card = train.card;

var pool: Pool = .{};
var memory: train.memory.Memory = .{};
var the_card: card.Card = .{};
var engine: train.card_model.Engine = undefined;
var times: card.Times = .{};
const print = std.debug.print;

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s}\n", .{ e, the_card.trouble() });
        break :blk false;
    };
    the_card.close();
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn run(init: std.process.Init) !bool {
    var buffer: [4096]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var words: [4][16]u8 = undefined;
    var lengths: [4]usize = @splat(0);
    var n: usize = 0;
    while (try argv.next()) |arg| : (n += 1) {
        if (n == 4 or arg.len > 16) return error.WrongArguments;
        @memcpy(words[n][0..arg.len], arg);
        lengths[n] = arg.len;
    }
    const what = std.meta.stringToEnum(enum { operators, models, cards, speed, size, products }, words[0][0..lengths[0]]) orelse return error.WrongArguments;
    try pool.start(8);
    defer pool.stop();
    const asks = what == .speed or what == .size;
    if (asks and n < 3) return error.WrongArguments;
    if (what != .size) {
        try the_card.open();
        print("{s}, {d} MB free\n", .{ the_card.name, try the_card.free() >> 20 });
    }
    if (what == .products) {
        var sizes: [3]usize = undefined;
        for (&sizes, words[1..], lengths[1..]) |*s, *w, l| s.* = try std.fmt.parseInt(usize, w[0..l], 10);
        return products(sizes[0], sizes[1], sizes[2]);
    }
    if (asks) return speed(words[1][0..lengths[1]], try std.fmt.parseInt(usize, words[2][0..lengths[2]], 10), words[3][0..lengths[3]], what == .size);
    if (what == .cards) return shared();
    var b: train.card_test.Bench = .{ .d = try the_card.load(256 << 20), .memory = &memory, .pool = &pool, .print = true };
    the_card.times = &times;
    if (what == .operators) try b.operators() else try b.models();
    return !b.failed;
}

fn shared() !bool {
    const S = struct {
        var others: [6]card.Card = @splat(.{});
        var devices: [6]card.Device = undefined;
    };
    the_card.close();
    defer for (&S.others) |*c| c.close();
    const there = card.Card.number();
    for (&S.others, &S.devices, 0..) |*c, *d, i| {
        try c.openAt(.{ .index = i % there });
        d.* = try c.load(64 << 20);
    }
    print("{d} graphics cards\n", .{there});
    var b: train.card_test.Bench = .{ .d = S.devices[0], .memory = &memory, .pool = &pool, .cards = &S.devices, .print = true };
    train.cards_test.all(&b) catch |e| {
        for (&S.others) |*c| if (c.code != 0) print("{s}\n", .{c.trouble()});
        return e;
    };
    return !b.failed;
}
fn products(rows: usize, cols: usize, inner: usize) !bool {
    const line = train.card_kernels.lineOf;
    const bytes = [3]usize{ rows * line(inner) * 2, @max(cols * line(inner), inner * line(cols)) * 2, rows * cols * 4 };
    var d = try the_card.load(bytes[0] + bytes[1] + bytes[2] + 1024);
    var at: [3]u64 = undefined;
    const numbers = try memory.take(u16, 1 << 20);
    for (numbers, 0..) |*x, i| x.* = train.card_kernels.toBrain(@floatCast(train.random.unit(1, i) - 0.5));
    for (&at, bytes) |*a, b| {
        a.* = try d.take(b);
        var done: usize = 0;
        while (done < b) : (done += numbers.len * 2) try d.put(a.* + done, std.mem.sliceAsBytes(numbers)[0..@min(numbers.len * 2, b - done)]);
    }
    const gauge = card.Gauge.open(&the_card);
    for ([_]u32{ 8, 1, 2, 3, 4, 6, 16, 8 }) |stack| inline for (.{ .product, .product_back }) |way| {
        const a = train.card_kernels.args(at, .{ inner, cols, rows, line(inner), line(if (way == .product_back) cols else inner), cols, stack, 0 }, .{1});
        try d.wait();
        const from = card.now();
        const times_each = 100;
        for (0..times_each) |_| try d.team(way, train.card_teams.productBlocks(cols, rows), 128 * 128 * inner, a);
        const now: card.Gauge.Now = if (gauge) |*g| g.read() else .{};
        try d.wait();
        const s = @as(f64, @floatFromInt(card.now() - from)) / 1e9;
        print("  {t}, {d} high: {d:.2} ms, {d:.2} million million products a second, {d} MHz, {d:.0} W, {d} C\n", .{ way, stack, s * 1000 / times_each, @as(f64, @floatFromInt(rows * cols * inner * times_each)) / s / 1e12, now.megahertz orelse 0, now.watts orelse 0, now.celsius orelse 0 });
    };
    return true;
}
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
fn shapeOf(name: []const u8) ?model.Shape {
    const Name = enum { @"135m", @"1b", @"3b", @"4b", @"8b", @"qwen3.5" };
    return switch (std.meta.stringToEnum(Name, name) orelse return null) {
        .@"135m" => .{ .vocab = 49152, .width = 576, .layers = 30, .heads = 9, .groups = 3, .head = 64, .inner = 1536, .eps = 1e-5, .tied = true },
        .@"1b" => .{ .vocab = 128256, .width = 2048, .layers = 16, .heads = 32, .groups = 8, .head = 64, .inner = 8192, .eps = 1e-5, .tied = true },
        .@"3b" => .{ .vocab = 128256, .width = 3072, .layers = 28, .heads = 24, .groups = 8, .head = 128, .inner = 8192, .eps = 1e-5, .tied = true },
        .@"4b" => .{ .vocab = 151936, .width = 2560, .layers = 36, .heads = 32, .groups = 8, .head = 128, .inner = 9728, .eps = 1e-6, .qk_norm = true, .tied = true },
        .@"qwen3.5" => .{ .vocab = 248320, .width = 1024, .layers = 24, .heads = 8, .groups = 2, .head = 256, .inner = 3584, .eps = 1e-6, .qk_norm = true, .tied = true, .gated = true, .delta = .{ .keys = 16, .key = 128, .values = 16, .value = 128, .kernel = 4 } },
        .@"8b" => .{ .vocab = 151936, .width = 4096, .layers = 36, .heads = 32, .groups = 8, .head = 128, .inner = 12288, .eps = 1e-6, .qk_norm = true },
    };
}

fn speed(size: []const u8, context: usize, all_more: []const u8, only_size: bool) !bool {
    const more = std.mem.trimEnd(u8, all_more, "i");
    const s = shapeOf(size) orelse return error.WrongArguments;
    const rank = 16;
    const random = train.random;
    // Every matrix is made of the same few numbers: only their count matters.
    const row = try memory.take(f32, @max(s.width, s.inner));
    for (row, 0..) |*x, i| x.* = @floatCast((random.unit(1, i) - 0.5) * 0.04);
    const blocks = try memory.take(u8, @max(s.inner, s.heads * s.query(), s.delta.mixed()) * s.width / 32 * 18);
    for (blocks, 0..) |*b, i| b.* = @truncate(random.mix(2, i));
    for (0..blocks.len / 18) |i| std.mem.writeInt(u16, blocks[i * 18 ..][0..2], @bitCast(@as(f16, 0.002)), .little);
    const ones = try memory.take(f32, @max(s.width, s.head));
    @memset(ones, 1);
    // Qwen3.5 turns a quarter of each head.
    const turns = try memory.take(f64, if (s.gated) s.head / 8 else s.head / 2);
    for (turns, 0..) |*t, i| t.* = std.math.pow(f64, 1e6, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(2 * turns.len)));
    const layers = try memory.take(model.Layer(f32), s.layers);
    const params_room = try memory.take(model.Param(f32), s.layers * model.module_count * 2);
    var count: u32 = 0;
    var numbers: usize = 0;
    for (layers, 0..) |*l, i| {
        l.* = .{ .first = .{ .gain = ones[0..s.width] }, .second = .{ .gain = ones[0..s.width] } };
        const state = s.delta.keys > 0 and i % 4 != 3;
        if (state) {
            const e = &s.delta;
            const sums = try memory.take(f32, e.mixed() * e.kernel);
            for (sums, 0..) |*x, j| x.* = @floatCast(random.unit(5, j) * 0.5);
            const zeros = try memory.take(f32, e.values);
            @memset(zeros, 0);
            l.still = .{ .sums = sums, .rate = zeros, .step = zeros, .gain = ones[0..e.value] };
        }
        if (s.qk_norm) {
            l.q = .{ .gain = ones[0..s.head] };
            l.k = .{ .gain = ones[0..s.head] };
        }
        for (&l.linear, std.enums.values(model.Module)) |*x, m| {
            const z = s.sizeOf(m, state);
            if (z[0] == 0) continue;
            const at = count;
            count += 2;
            x.* = .{ .out = z[0], .in = z[1], .weight = .{ .packed_rows = .{ .type = .q4_0, .bytes = blocks[0 .. z[0] * z[1] / 32 * 18] } }, .a = at, .b = at + 1 };
            for (params_room[at..][0..2], [_][2]usize{ .{ rank, z[1] }, .{ z[0], rank } }, 0..) |*p, q, both| {
                p.* = .{ .rows = q[0], .cols = q[1], .w = try memory.take(f32, q[0] * q[1]) };
                for (p.w, 0..) |*w, j| w.* = if (both == 0) row[j % row.len] else 0;
                numbers += p.w.len;
            }
        }
    }
    // A layer has only some of the modules.
    const params = params_room[0..count];
    const rows: train.matrix.Rows(f32) = .of(row.ptr, 0);
    const S = struct {
        var m: model.Model(f32) = undefined;
    };
    S.m = .{ .shape = s, .pool = &pool, .table = .{ .plain = rows }, .out = .{ .plain = rows }, .last = .{ .gain = ones[0..s.width] }, .layers = layers, .params = params, .scale = 2, .rank = rank, .turns = turns };
    try engine.init(&memory, &S.m, .{ .most = context, .dropout = false, .states = .eight });
    // Without a card: the least that it takes.
    if (!only_size) {
        const room = try the_card.free() -| (512 << 20);
        if (std.mem.endsWith(u8, all_more, "i")) try engine.putInputsAway();
        if (std.mem.findScalar(u8, more, '+')) |at| try engine.putAway(try std.fmt.parseInt(usize, more[at + 1 ..], 10)) else _ = try engine.fit(room);
        try engine.keepMore(room);
        print("{d} layers wait in RAM, {d} MB\n", .{ engine.plan.away, engine.ramBytes() >> 20 });
    }
    print("{s} at {d}: {d} million numbers learn, {d} MB of graphics memory, the work of {d} of {d} layers kept\n", .{ size, context, numbers / 1_000_000, engine.d.used >> 20, engine.work.len, s.layers });
    if (only_size) return true;
    if (engine.d.used > try the_card.free()) {
        print("that is more than there is\n", .{});
        return false;
    }
    var from = card.now();
    const bytes = engine.ramBytes();
    const ram = if (bytes == 0) &[_]u8{} else the_card.pin(bytes) orelse return error.NotEnoughMemory;
    try engine.fill(try the_card.load(engine.d.used), @constCast(ram));
    const states = try memory.take(train.optimizer.State, params.len);
    for (states, params) |*x, *p| x.* = try .init(.eight, &memory, p.w.len);
    try engine.push(states);
    print("loaded in {d} ms\n", .{(card.now() - from) / 1_000_000});
    const gauge = card.Gauge.open(&the_card);
    const tokens = try memory.take(u32, context);
    const targets = try memory.take(i32, context);
    for (tokens, targets, 0..) |*t, *g, i| {
        t.* = @intCast(random.mix(3, i) % s.vocab);
        g.* = @intCast(random.mix(4, i) % s.vocab);
    }
    const line: model.Line = .{ .tokens = tokens, .targets = targets, .segments = &.{.{ .start = 0, .end = @intCast(context) }} };
    if (std.mem.eql(u8, more, "parts")) the_card.times = &times;
    const lines = std.fmt.parseInt(usize, more[0 .. std.mem.findScalar(u8, more, '+') orelse more.len], 10) catch 4;
    var first: [2]f64 = undefined;
    var good = true;
    from = card.now();
    var done: usize = 0;
    var paused: u64 = 0;
    for (0..lines) |i| {
        try engine.forget();
        const began = card.now();
        const loss = try engine.train(&line, &.{ .scale = 1 });
        try engine.d.wait();
        const ms = (card.now() - began) / 1_000_000;
        const square = try engine.square();
        const now: card.Gauge.Now = if (gauge) |*g| g.read() else .{};
        const heat = now.celsius orelse 0;
        print("  line {d}: {d} ms, loss {d:.4}, gradient {e:.6}, {d} C, {d} MHz\n", .{ i, ms, loss / @as(f64, @floatFromInt(context)), @sqrt(square), heat, now.megahertz orelse 0 });
        if (i == 0) first = .{ loss, square } else good = good and first[0] == loss and first[1] == square;
        good = good and std.math.isFinite(loss) and std.math.isFinite(square) and square > 0;
        // The first line waits for the driver to make the kernels ready.
        if (i == 0) from = card.now() else done += context;
        // As hot as the card lets itself become: it may cool first.
        if (heat >= 87 and i + 1 < lines) {
            const hot = card.now();
            while ((gauge.?.read().celsius orelse 0) >= 80 and card.now() - hot < 60 * std.time.ns_per_s) if (comptime @import("builtin").os.tag == .windows) Sleep(500);
            from += card.now() - hot;
            paused += card.now() - hot;
        }
        if (card.now() - from + paused > 150 * std.time.ns_per_s) break;
    }
    the_card.addTimes();
    if (bytes > 0) print("copies took {d:.0} ms, the card waited {d:.0} ms for them\n", .{ the_card.aside.copying, the_card.aside.waiting });
    if (paused > 0) print("{d} s of pauses to cool are not counted\n", .{paused / std.time.ns_per_s});
    if (done > 0) print("{d} tokens a second\n", .{done * std.time.ns_per_s / (card.now() - from)});
    const before = card.now();
    for (0..params.len) |i| try engine.update(i, &.{ .step = 1, .rate = 1e-4, .decay = 0, .beta1 = 0.9, .beta2 = 0.999 });
    try engine.d.wait();
    print("the optimizer: {d} ms\n", .{(card.now() - before) / 1_000_000});
    for (times.list[0..times.n]) |*t| print("  {s}: {d} times, {d} ms\n", .{ t.name, t.count, t.ns / 1_000_000 });
    if (!good) print("the same line gave other numbers, or none\n", .{});
    return good;
}
