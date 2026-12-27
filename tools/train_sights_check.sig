//! Compares rows with pictures, as a run reads them, against transformers:
//!
//!   python tools/train_sights_reference.py OUT MODEL
//!   train_sights_check OUT MODEL
//!
//! For each row the tokens and what is learned, where its pictures stand and
//! how large they are, their dots, the places on the three axes, what the
//! eyes make of them, and the loss on the processor. The line ends with PASS
//! only when all that the reference holds was compared.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = train.model;
const load = train.load;
const rows = train.rows;
const Sights = train.sights.Sights;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var loaded: load.Loaded = .{};
    var reference: load.Weights = .{};
    var words: train.words.Words = .{};
    var template: train.jinja.Template = .{};
    var list: rows.Rows = .{};
    var sights: Sights = .{};
    var room: [2][2048]u8 = undefined;
};
var compared: usize = 0;
var good = true;

pub fn main(init: std.process.Init) u8 {
    run(init) catch |e| {
        print("{t}: {s} {s} {s} {s}\n", .{ e, S.loaded.why, S.words.trouble, S.sights.why, train.files.trouble });
        good = false;
    };
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn numbers(comptime f: []const u8, args: anytype) ![]f32 {
    var b: [100]u8 = undefined;
    const name = try std.fmt.bufPrint(&b, f, args);
    const v = S.reference.index[0].view(name) orelse {
        print("the reference has no {s}\n", .{name});
        return error.WeightMissing;
    };
    const out = try S.memory.take(f32, v.data.len / 4);
    @memcpy(std.mem.sliceAsBytes(out), v.data[0 .. out.len * 4]);
    return out;
}
/// `far`: how far one number may be off. `limit`: how far all are, as a share
/// of their length.
fn stage(comptime f: []const u8, args: anytype, got: []const f32, far: f64, limit: f64) !void {
    const want = try numbers(f, args);
    compared += 1;
    if (want.len != got.len or want.len == 0) {
        print("WRONG " ++ f ++ ": {d} numbers, not {d}\n", args ++ .{ got.len, want.len });
        good = false;
        return;
    }
    var most: f64 = 0;
    var off: f64 = 0;
    var all: f64 = 0;
    for (got, want) |a, b| {
        const x = @abs(@as(f64, a) - b);
        most = @max(most, x);
        off += x * x;
        all += @as(f64, b) * b;
    }
    const share = @sqrt(off / @max(all, 1e-30));
    const right = std.math.isFinite(off) and most <= far and share <= limit;
    print("{s}" ++ f ++ ": one off by {e:.1} at most, all by {e:.1}\n", .{if (right) "" else "WRONG "} ++ args ++ .{ most, share });
    good = good and right;
}
const any = std.math.inf(f64);

fn run(init: std.process.Init) !void {
    var buffer: [8192]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var paths: [2][]const u8 = undefined;
    for (&paths, &S.room) |*p, *to| {
        const arg = try argv.next() orelse return error.WrongArguments;
        if (arg.len > to.len) return error.WrongArguments;
        @memcpy(to[0..arg.len], arg);
        p.* = to[0..arg.len];
    }
    const out, const folder = paths;
    const memory = &S.memory;
    try S.pool.start(12);
    defer S.pool.stop();
    defer memory.close();
    defer S.loaded.close();
    var b: [4096]u8 = undefined;
    try S.reference.open(memory, try train.files.join(&b, out, "reference"));
    defer S.reference.close();

    // As a run does it.
    const tokenizer = try train.files.Map.open(try train.files.join(&b, folder, "tokenizer.json"));
    const config = try train.files.Map.open(try train.files.join(&b, folder, "tokenizer_config.json"));
    const template = train.files.Map.open(try train.files.join(&b, folder, "chat_template.jinja")) catch train.files.Map{};
    try S.words.open(memory, tokenizer.bytes, config.bytes, template.bytes);
    S.template.read(S.words.template) catch |e| {
        print("{s}\n", .{S.template.problem()});
        return e;
    };
    S.sights = .{ .memory = memory, .folder = out, .limits = train.sights.Limits.read(folder, 0) orelse return error.OtherColours };
    const pad = S.words.special(train.run.picture_pad) orelse return error.NoSign;
    const text = try train.files.Map.open(try train.files.join(&b, out, "rows.jsonl"));
    try S.list.read(memory, &S.words, &S.template, text.bytes, .{ .form = .chat, .context = 16384, .sights = S.sights.finder(train.run.picture_sign, pad) });
    const count: usize = @intFromFloat((try numbers("rows", .{}))[0]);
    compared += 1;
    if (S.list.list.len != count or S.list.skipped > 0) {
        print("{d} of {d} rows were read, {d} left out: {s} {s}\n", .{ S.list.list.len, count, S.list.skipped, S.sights.why, S.list.why });
        return error.OtherRows;
    }

    const l = &S.loaded;
    try l.open(memory, &S.pool, folder, .{ .adapter = .{ .rank = 4, .alpha = 4 }, .states = true, .squares = S.sights.largest });
    try l.here();
    const m = &l.model;
    try m.prepare(memory, S.list.longest, .on, false, false);
    m.renew();
    try S.sights.begin(m, S.list.most_squares);
    var room = try rows.Room.init(memory, S.list.longest);
    try room.sees(memory, S.list.most_seen);
    var stream = try rows.Stream.init(memory, &S.list, null, 0, count);
    for (0..count) |i| {
        const line = stream.next(&room) orelse return error.OtherRows;
        const n = line.pictures.len;
        const flat = try memory.take(f32, 3 * line.tokens.len);
        for (line.tokens, flat[0..line.tokens.len]) |t, *o| o.* = @floatFromInt(t);
        try stage("tokens.{d}", .{i}, flat[0..line.tokens.len], 0, 0);
        for (line.targets, flat[0..line.tokens.len]) |t, *o| o.* = @floatFromInt(t);
        try stage("targets.{d}", .{i}, flat[0..line.tokens.len], 0, 0);
        if (n > 0) {
            for (line.axes, 0..) |x, k| for (x, flat[k * 3 ..][0..3]) |v, *o| {
                o.* = @floatFromInt(v);
            };
            try stage("places.{d}", .{i}, flat, 0, 0);
            const own = try memory.take(f32, 3 * n);
            for (line.pictures, 0..) |*p, k| for ([_]u32{ p.at, p.high, p.wide }, own[k * 3 ..][0..3]) |v, *o| {
                o.* = @floatFromInt(v);
            };
            try stage("pictures.{d}", .{i}, own, 0, 0);
            try S.sights.show(m, room.pictures[0..n], room.which[0..n]);
            for (room.pictures[0..n], room.which[0..n], 0..) |*p, which, k| {
                const o = &S.sights.list[which];
                const dots = try memory.take(u8, o.squares() * 3 * 16 * 16);
                try Sights.draw(o, dots);
                const real = try memory.take(f32, dots.len);
                for (real, dots) |*x, v| x.* = @floatFromInt(v);
                // One step of 256 at most, from another order of the sums.
                try stage("dots.{d}.{d}", .{ i, k }, real, 1, 1e-3);
                try stage("seen.{d}.{d}", .{ i, k }, p.vectors, any, 3e-3);
            }
        }
        const loss: f32 = @floatCast(try m.loss(&line));
        try stage("loss.{d}", .{i}, &.{loss}, any, 2e-3);
    }
    const held = S.reference.index[0].tensors.len;
    print("{d} of {d} compared, in {d} rows with {d} different pictures\n", .{ compared, held, count, S.sights.count });
    if (compared != held or count == 0 or S.sights.count == 0) good = false;
}
