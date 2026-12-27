//! Tries the loss of the picture model on real pictures and the real model:
//!
//!   train_picture_flow_check VAE TEXT_ENCODER TRANSFORMER.gguf ROWS.jsonl OUT_FOLDER SIDE
//!
//! Prepares the rows (on the card, unless OUT_FOLDER has them already) and
//! measures the loss of the first two pictures at four levels of noise, on
//! the processor. A model that is asked in the right way, with the right sign,
//! time and order of numbers, loses far less than one that always answers
//! nothing. SIDE 256 is enough. Ends with PASS or FAIL.
//!
//! It is built with src/train/picture_root.sig as `train`, not with root.sig.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const gen = @import("image_gen");
const Pool = @import("task_pool").Pool;
const print = std.debug.print;
const levels = 4;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var coder: train.coder.Coder = undefined;
    var prepared: train.prepare.Prepared = .{};
    var file: gen.weights.Gguf = .{};
    var model: train.model.Model(f32) = undefined;
    var words: [6][2048]u8 = undefined;
};

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s} {s}; {s}\n", .{ e, gen.weights.file_name, gen.weights.misfit, train.files.trouble });
        break :blk false;
    };
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn step(_: *anyopaque, _: train.prepare.Watch.Part, _: usize, _: usize) bool {
    return false;
}
fn run(init: std.process.Init) !bool {
    var buffer: [16 << 10]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var given: [6][]const u8 = undefined;
    var n: usize = 0;
    while (try argv.next()) |arg| : (n += 1) {
        if (n == 6 or arg.len > 2048) return error.WrongArguments;
        @memcpy(S.words[n][0..arg.len], arg);
        given[n] = S.words[n][0..arg.len];
    }
    if (n != 6) return error.WrongArguments;
    try S.pool.start(12);
    defer S.pool.stop();
    defer S.memory.close();
    const how: train.prepare.How = .{ .folder = given[4], .side = try std.fmt.parseInt(usize, given[5], 10) };
    const sizes = train.rows.Sizes.of(how.side, true) orelse return error.WrongArguments;
    const cut = std.mem.lastIndexOfAny(u8, given[3], "/\\") orelse return error.WrongArguments;
    var text = try train.files.Map.open(given[3]);
    defer text.close();
    var rows: train.rows.Rows = .{};
    try rows.read(&S.memory, text.bytes, given[3][0..cut], "trigger");
    try S.coder.open(&S.pool, given[0], given[1], sizes.list[0]);
    {
        defer S.coder.close();
        try S.prepared.make(&S.memory, &S.coder, rows.list, &how, .{ .context = &rows, .step = step });
    }
    const p = &S.prepared;
    var map = try train.files.Map.open(given[2]);
    defer map.close();
    gen.weights.file_name = "the picture model";
    try S.file.open(map.bytes);
    S.model = .{ .shape = .{}, .pool = &S.pool };
    const m = &S.model;
    try train.load.fromGguf(m, &S.memory, &S.file);
    const patch = train.flow.patch;
    const most = how.side * how.side / 256;
    try m.prepare(&S.memory, most, p.most_words, false, false);
    var flow = try train.flow.Flow(f32).init(&S.memory, most, patch, 0);
    const latents = try S.memory.take(f32, most * patch);
    const tokens = try S.memory.take(f32, most * patch);
    const words = try S.memory.take(f32, p.most_words * p.word_width);
    var good = true;
    for (0..@min(2, p.pictures.len)) |i| {
        const size = p.sizeOf(i);
        const all = size.pixels() / 256 * patch;
        try p.latentsOf(i, 1, latents[0..all]);
        train.flow.toTokens(latents[0..all], size.high / 8, size.wide / 8, tokens[0..all]);
        const count = try p.wordsOf(i, 1, words);
        var sums = [2]f64{ 0, 0 };
        for (0..levels) |k| {
            const look: train.flow.Look = .{
                .high = size.high / 16,
                .wide = size.wide / 16,
                .picture = tokens[0..all],
                .words = words[0 .. count * p.word_width],
                .level = (train.flow.Levels{}).fixed(k, levels),
                .key = 100 + k,
            };
            const loss = try flow.pass(m, &look, 1, null);
            const nothing = train.flow.nothing(&look, latents);
            sums[0] += loss;
            sums[1] += nothing;
            print("picture {d}, level {d:.2}: loss {d:.4}, of an empty answer {d:.4}\n", .{ i, look.level, loss, nothing });
        }
        if (!(sums[0] < 0.6 * sums[1])) good = false;
    }
    return good;
}
