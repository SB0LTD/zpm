//! Does a GGUF file hold what the engine practised?
//!
//!   train_practise_check MODEL RESULT FILE.gguf
//!
//! MODEL: the folder the training began with. RESULT: the adapter, or "-"
//! when MODEL is the result of learning with all weights. Each matrix of the
//! layers is made as in a pass of the training, its adapter in it and rounded,
//! and compared with the file's. The exporter adds the adapter in another
//! order: one number in a thousand may lie on the next level.
//! tools/train_practise_reference.py says the same without this engine.
const std = @import("std");
const process = @import("sig_process");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const model = train.model;
const load = train.load;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var loaded: load.Loaded = .{};
    var earlier: load.Earlier = .{};
    var file: load.Weights = .{};
    var room: [3][2048]u8 = undefined;
    var why: []const u8 = "";
};

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s} {s} {s}\n", .{ e, S.why, S.loaded.why, train.files.trouble });
        break :blk false;
    };
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}

fn run(init: std.process.Init) !bool {
    var buffer: [8192]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var paths: [3][]const u8 = undefined;
    for (&paths, &S.room) |*p, *to| {
        const arg = try argv.next() orelse return error.WrongArguments;
        if (arg.len > to.len) return error.WrongArguments;
        @memcpy(to[0..arg.len], arg);
        p.* = to[0..arg.len];
    }
    const folder, const result, const file = paths;
    const memory = &S.memory;
    try S.pool.start(12);
    defer S.pool.stop();
    defer memory.close();
    const whole = std.mem.eql(u8, result, "-");
    if (!whole) try S.earlier.open(memory, result, &S.why);
    defer if (!whole) S.earlier.close();
    const l = &S.loaded;
    try l.open(memory, &S.pool, folder, .{ .adapter = if (whole) null else S.earlier.adapter, .earlier = if (whole) null else &S.earlier });
    defer l.close();
    if (!load.Weights.isGguf(file)) return error.WrongArguments;
    try S.file.open(memory, file);
    defer S.file.close();
    // GGUF files of Mistral's models have their heads turned as Llama's.
    if (l.config.kind == .mistral) l.config.kind = .llama;

    const m = &l.model;
    var widest: usize = 0;
    for (m.layers) |*x| for (&x.linear) |*o| {
        widest = @max(widest, o.in * o.out);
    };
    m.wide = try memory.take(load.F, widest);
    m.renew();
    var compared: usize = 0;
    var learned: usize = 0;
    var same: usize = 0;
    var wrong: usize = 0;
    var b: [160]u8 = undefined;
    for (m.layers, 0..) |*x, i| for (&x.linear, 0..) |*o, at| {
        if (o.in == 0) continue;
        const module: model.Module = std.enums.values(model.Module)[at];
        const part = switch (module) {
            .gate_proj, .up_proj, .down_proj => "mlp",
            else => "self_attn",
        };
        const name = try std.fmt.bufPrint(&b, "model.layers.{d}.{s}.{t}.weight", .{ i, part, module });
        const there = try l.view(&S.file, name, o.out, o.in, 2);
        if (there.kind != .boxed or (there.type != .q4_0 and there.type != .q8_0)) {
            print("WRONG {s}: the file has it as {s}, which cannot be practised\n", .{ name, there.type.label() });
            wrong += 1;
            continue;
        }
        m.practise = there.type;
        const mine = m.rounded(o);
        const levels: f32 = if (there.type == .q4_0) 8 else 127;
        var other: usize = 0;
        var most: f32 = 0;
        for (0..o.out) |row| {
            // DoRA's lengths come after the rounding; they turn no level.
            const by: load.F = if (o.length == model.no_param) 1 else m.params[o.length].w[row] / o.now[row];
            var first: usize = 0;
            while (first < o.in) : (first += 32) {
                var u: [32]load.F = undefined;
                var v: [32]load.F = undefined;
                const p = mine.part(row, first, &u);
                const q = there.part(row, first, &v);
                var top: f32 = 1e-30;
                for (q) |y| top = @max(top, @abs(y));
                for (p, q) |a, c| {
                    const far = @abs(a * by - c) / top * levels;
                    // (a number that is none counts as wrong)
                    if (!(far <= 0.25)) other += 1;
                    if (!(far <= most)) most = far;
                }
            }
        }
        compared += 1;
        if (o.a != model.no_param) learned += 1;
        if (other == 0) same += 1;
        if (other * 1000 > o.in * o.out or !(most <= 1.6)) {
            wrong += 1;
            print("WRONG {s}: {d} of {d} numbers are on another level, one by {d:.2} steps\n", .{ name, other, o.in * o.out, most });
        }
    };
    print("{d} matrices compared, {d} of them with an adapter: {d} are the same on every level, {d} are other ones\n", .{ compared, learned, same, wrong });
    return compared > 0 and wrong == 0 and (whole or learned > 0);
}
