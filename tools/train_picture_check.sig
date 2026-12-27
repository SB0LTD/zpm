//! Tries the preparation of pictures with the real models, on the card:
//!
//!   train_picture_check VAE TEXT_ENCODER ROWS.jsonl OUT_FOLDER SIDE
//!
//! Prepares all rows twice (the second time nothing may be worked out), turns
//! the latents back into pixels and compares them with the picture. A picture
//! that comes back is off by a few hundredths. Ends with PASS or FAIL.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const gen = @import("image_gen");
const picture = @import("picture");
const Pool = @import("task_pool").Pool;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var coder: train.coder.Coder = undefined;
    var prepared: train.prepare.Prepared = .{};
    var again: train.prepare.Prepared = .{};
    var card: gen.device.Card = undefined;
    var words: [5][2048]u8 = undefined;
};

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s} {s}; {s}\n", .{ e, gen.weights.file_name, gen.weights.misfit, train.files.trouble });
        break :blk false;
    };
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn step(_: *anyopaque, part: train.prepare.Watch.Part, done: usize, all: usize) bool {
    print("  {t} {d} of {d}\n", .{ part, done, all });
    return false;
}
/// How far these pixels are from the picture's own, on the mean, of -1 to 1.
fn apart(path: []const u8, size: train.rows.Size, pixels: []const f32) !f64 {
    var work: train.memory.Memory = .{};
    defer work.close();
    var map = try train.files.Map.open(path);
    defer map.close();
    const seen = try picture.examine(map.bytes);
    const cut: train.rows.Cut = .of(seen.width(), seen.height(), size);
    const own = try work.take(u8, size.pixels() * 3);
    try train.prepare.Prepared.cutOut(&work, map.bytes, &seen, &cut, size, own);
    var sum: f64 = 0;
    for (own, pixels[0..own.len]) |x, y| sum += @abs(@as(f64, @floatFromInt(x)) / 127.5 - 1 - y);
    return sum / @as(f64, @floatFromInt(own.len));
}
fn run(init: std.process.Init) !bool {
    var buffer: [16 << 10]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var given: [5][]const u8 = undefined;
    var n: usize = 0;
    while (try argv.next()) |arg| : (n += 1) {
        if (n == 5 or arg.len > 2048) return error.WrongArguments;
        @memcpy(S.words[n][0..arg.len], arg);
        given[n] = S.words[n][0..arg.len];
    }
    if (n != 5) return error.WrongArguments;
    try S.pool.start(8);
    defer S.pool.stop();
    defer S.memory.close();
    const side = try std.fmt.parseInt(usize, given[4], 10);
    const how: train.prepare.How = .{ .folder = given[3], .side = side, .silent = 0.1 };
    const sizes = train.rows.Sizes.of(side, true) orelse return error.WrongArguments;
    var text = try train.files.Map.open(given[2]);
    defer text.close();
    var rows: train.rows.Rows = .{};
    const cut = std.mem.lastIndexOfAny(u8, given[2], "/\\") orelse return error.WrongArguments;
    try rows.read(&S.memory, text.bytes, given[2][0..cut], "trigger");
    var from = gen.device.now();
    try S.coder.open(&S.pool, given[0], given[1], sizes.list[0]);
    errdefer S.coder.close();
    const watch: train.prepare.Watch = .{ .context = &rows, .step = step };
    try S.prepared.make(&S.memory, &S.coder, rows.list, &how, watch);
    const p = &S.prepared;
    print("{d} pictures, {d} captions, longest {d}; {d} made in {d} ms, {d} bad {s}, {d} enlarged\n", .{ p.pictures.len, p.words.len, p.most_words, p.found.made, (gen.device.now() - from) / 1_000_000, p.found.bad, p.found.why, p.found.small });
    from = gen.device.now();
    try S.again.make(&S.memory, &S.coder, rows.list, &how, watch);
    print("again: {d} made in {d} ms\n", .{ S.again.found.made, (gen.device.now() - from) / 1_000_000 });
    S.coder.close();
    var good = S.again.found.made == 0;

    // What the captions hold, and that each differs from the next.
    const words = try S.memory.take(f32, p.most_words * p.word_width);
    for (0..p.pictures.len) |i| {
        const count = try p.wordsOf(i, 5, words);
        var sum: f64 = 0;
        for (words[0 .. count * p.word_width]) |x| sum += @as(f64, x) * x;
        print("caption {d}: {d} words, rms {d:.2}\n", .{ i, count, @sqrt(sum / @as(f64, @floatFromInt(count * p.word_width))) });
    }

    var map = try train.files.Map.open(given[0]);
    defer map.close();
    var vae: gen.vae.Vae = .{};
    try vae.open(map.bytes);
    try S.card.open();
    defer S.card.close();
    const plan: gen.device.Device = .{ .pool = &S.pool };
    var d: gen.device.Device = try .onCard(&S.pool, &S.card, gen.vae.Vae.decodeBytes(&plan, side / 8, side / 8));
    defer d.close();
    const pixels = try S.memory.take(f32, side * side * 3);
    for (p.pictures, 0..) |*own, i| {
        const size = p.sizeOf(i);
        const latents = try S.memory.take(f32, size.pixels() / 64 * 16);
        try p.latentsOf(i, 1, latents);
        var sum: f64 = 0;
        for (latents) |x| sum += @as(f64, x) * x;
        const rms = @sqrt(sum / @as(f64, @floatFromInt(latents.len)));
        try vae.decode(&d, latents, size.high / 8, size.wide / 8, pixels[0 .. size.pixels() * 3]);
        const off = try apart(rows.list[own.row].path, size, pixels);
        print("picture {d}: {d} x {d}, latents rms {d:.2}, comes back off by {d:.3}\n", .{ i, size.wide, size.high, rms, off });
        if (off > 0.1 or rms < 0.05 or rms > 4) good = false;
    }
    return good;
}
