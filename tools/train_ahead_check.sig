//! Writes what the heads that guess ahead (src/train/ahead.sig) make of small
//! chance numbers, for train_ahead_reference.py to hold against PyTorch:
//!
//!   train_ahead_check OUT
//!   python tools/train_ahead_reference.py OUT
//!
//! OUT gets a folder for each kind with everything that goes in, the loss and
//! the gradient of every matrix.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const ahead = train.ahead;
const files = train.files;
const Head = ahead.Head(f32);
const print = std.debug.print;

const width = 24;
const vocab = 40;
const length = 14;
const ids = [_]u32{ 0, 2, 3, 5, 8, 11, 13, 17, 19, 21, 22, 30, 31, 38 };
const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var head: Head = undefined;
    var path: [2048]u8 = undefined;
    var name: [2100]u8 = undefined;
    var text: [2000]u8 = undefined;
};

pub fn main(init: std.process.Init) u8 {
    run(init) catch |e| {
        print("{t}: {s}\n", .{ e, files.trouble });
        return 1;
    };
    return 0;
}
fn noise(n: usize, key: u64, size: f32) ![]f32 {
    const out = try S.memory.take(f32, n);
    for (out, 0..) |*x, i| x.* = size * @as(f32, @floatCast(2 * train.random.unit(key, i) - 1));
    return out;
}
fn run(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    const arg = try argv.next() orelse {
        print("train_ahead_check OUT\n", .{});
        return error.WrongArguments;
    };
    if (arg.len > S.path.len) return error.WrongArguments;
    @memcpy(S.path[0..arg.len], arg);
    const out = S.path[0..arg.len];
    if (!files.makeFolder(out)) return error.FolderProblem;
    try S.pool.start(4);
    defer S.pool.stop();
    for (std.enums.values(ahead.Kind)) |kind| {
        defer S.memory.close();
        try one(out, kind);
        print("{t}: written\n", .{kind});
    }
}
fn one(out: []const u8, kind: ahead.Kind) !void {
    const m = &S.memory;
    const few = kind == .eagle3;
    const shape: ahead.Shape = .{ .kind = kind, .width = width, .layers = if (kind == .dspark) 2 else 1, .heads = 4, .groups = 2, .head = 8, .inner = 32, .eps = 1e-6, .qk_norm = !few, .gated = kind == .mtp, .taps = if (kind == .mtp) 1 else if (few) 3 else 5, .words = if (few) ids.len else vocab, .vocab = vocab, .rank = if (kind == .dspark) 6 else 0, .block = 4, .mask = vocab - 1 };
    const table = try noise(vocab * width, 1, 1);
    const big_out = try noise(shape.words * width, 2, 1);
    const turns = try m.take(f64, if (kind == .mtp) 2 else 4);
    for (turns, 0..) |*t, i| t.* = std.math.pow(f64, 10000, -@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(turns.len)));
    S.head = .{ .shape = shape, .pool = &S.pool, .table = .of(table.ptr, width), .big_out = .of(big_out.ptr, width), .ids = if (few) &ids else &.{}, .turns = turns };
    const h = &S.head;
    try h.make(m, 3);
    for (h.params, 0..) |*p, i| {
        p.g = try m.take(f32, p.w.len);
        for (p.w, try noise(p.w.len, 50 + i, 0.4)) |*x, y| x.* += y;
    }
    const rounds = 3;
    try h.prepare(m, 4 * length, 6 * length, 2 * length, rounds, true);
    const tokens = try m.take(u32, length);
    const tokens_f = try m.take(f32, length);
    for (tokens, tokens_f, 0..) |*t, *f, i| {
        t.* = @intFromFloat(train.random.unit(9, i) * vocab);
        f.* = @floatFromInt(t.*);
    }
    const counts = try m.take(bool, length);
    const counts_f = try m.take(f32, length);
    for (counts, counts_f, 0..) |*c, *f, i| {
        c.* = i > 3 and i + 1 < length;
        f.* = @floatFromInt(@intFromBool(c.*));
    }
    const taps = try noise(length * shape.taps * width, 4, 2);
    const last = try noise(length * width, 5, 1);
    const loss = (try h.lesson(&.{ .tokens = tokens, .taps = taps, .last = last, .counts = counts }, 1000, 7, true)).?;
    const one_loss = try m.take(f32, 1);
    one_loss[0] = @floatCast(loss);
    const anchors = try m.take(f32, @max(1, h.blocks_now));
    for (anchors[0..h.blocks_now], h.anchors[0..h.blocks_now]) |*o, a| o.* = @floatFromInt(a);
    const turns_f = try m.take(f32, turns.len);
    for (turns_f, turns) |*o, x| o.* = @floatCast(x);

    const list = try m.take(files.Tensor, h.params.len * 2 + 10);
    var n: usize = 0;
    for ([_]struct { []const u8, []const f32, usize }{
        .{ "table", table, width },     .{ "big_out", big_out, width }, .{ "tokens", tokens_f, 1 }, .{ "counts", counts_f, 1 }, .{ "taps", taps, shape.taps * width },
        .{ "last", last, width },       .{ "loss", one_loss, 1 },       .{ "anchors", anchors, 1 }, .{ "turns", turns_f, 1 },
    }) |x| {
        list[n] = .{ .name = x[0], .shape = .{ x[1].len / x[2], x[2] }, .numbers = x[1] };
        n += 1;
    }
    for (h.params) |*p| for ([_][]const u8{ "w", "g" }, [_][]const f32{ p.w, p.g }) |lead, x| {
        const name = try m.take(u8, 100);
        list[n] = .{ .name = try std.fmt.bufPrint(name, "{s}.{s}", .{ lead, p.name }), .shape = .{ p.rows, p.cols }, .numbers = x };
        n += 1;
    };
    var f: files.Folder = .{};
    try f.begin(try std.fmt.bufPrint(&S.name, "{s}/{t}", .{ out, kind }), 32 << 20);
    errdefer f.drop();
    try files.writeTensors(&f, "numbers.safetensors", list[0..n], try m.take(u8, 4096 + n * 300));
    try f.file("shape.json", try std.fmt.bufPrint(&S.text, "{{\"kind\":\"{t}\",\"width\":{d},\"layers\":{d},\"heads\":{d},\"groups\":{d},\"head\":{d},\"rounds\":{d},\"block\":{d},\"mask\":{d},\"gated\":{},\"qk_norm\":{}}}", .{ kind, width, shape.layers, shape.heads, shape.groups, shape.head, rounds, shape.block, shape.mask, shape.gated, shape.qk_norm }));
    try f.finish();
}
