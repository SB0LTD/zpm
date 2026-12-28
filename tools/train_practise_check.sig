//! Does an exported file hold what the engine practised?
//!
//!   train_practise_check MODEL RESULT FILE.gguf
//!   train_practise_check MODEL RESULT FOLDER FORMAT
//!
//! FOLDER: safetensors in 8 or 4 bits; FORMAT: what was practised, as the
//! training's settings call it, such as fp8 or nvfp4.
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
const exported = @import("model_export");
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var loaded: load.Loaded = .{};
    var earlier: load.Earlier = .{};
    var file: load.Weights = .{};
    var room: [4][2048]u8 = undefined;
    var region: [256 << 20]u8 = undefined;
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
    var paths: [4][]const u8 = @splat("");
    for (&paths, &S.room, 0..) |*p, *to, i| {
        const arg = try argv.next() orelse if (i == 3) break else return error.WrongArguments;
        if (arg.len > to.len) return error.WrongArguments;
        @memcpy(to[0..arg.len], arg);
        p.* = to[0..arg.len];
    }
    const folder, const result, const file, const format = paths;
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
    if (format.len > 0) return small(file, format, whole);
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
        m.practise = if (there.type == .q4_0) .q4_0 else .q8_0;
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

fn small(folder: []const u8, format: []const u8, whole: bool) !bool {
    const memory = &S.memory;
    const m = &S.loaded.model;
    const how = train.practise.Format.fromWord(format) orelse return error.WrongArguments;
    var space = exported.Storage.init(&S.region);
    var c: exported.catalog.Catalog = .{};
    try c.openFolder(folder, &space);
    defer c.close();
    const said = train.json.Value.of(try exported.catalog.readText(try space.print("{s}/config.json", .{folder}), &space)).get("quantization_config");
    const kind = exported.small_formats.readConfig(exported.json.Value.parse(said.raw) orelse return error.WrongArguments) orelse return error.WrongArguments;
    if (how.kind() == null or kind.codes() != how.kind().?.codes() or kind.scales() != how.kind().?.scales()) {
        print("WRONG: the folder holds {s}, and {s} was practised\n", .{ kind.label(), how.label() });
        return false;
    }
    try c.unpack(kind, &space);
    var widest: usize = 0;
    var longest: usize = 0;
    for (m.layers) |*x| for (&x.linear) |*o| {
        widest = @max(widest, o.in * o.out);
        longest = @max(longest, o.in);
    };
    m.wide = try memory.take(load.F, widest);
    const theirs = try memory.take(f32, longest);
    m.practise = how;
    m.renew();
    var compared: usize = 0;
    var learned: usize = 0;
    var wrong: usize = 0;
    var b: [160]u8 = undefined;
    for (m.layers, 0..) |*x, i| for (&x.linear, 0..) |*o, at| {
        if (o.in == 0) continue;
        const module: model.Module = std.enums.values(model.Module)[at];
        const name = try std.fmt.bufPrint(&b, "model.layers.{d}.{s}.{t}.weight", .{ i, switch (module) {
            .gate_proj, .up_proj, .down_proj => @as([]const u8, "mlp"),
            else => "self_attn",
        }, module });
        const place = c.find(name) orelse return error.MissingTensor;
        if (c.tensors[place].pack == 0 or c.tensors[place].count() != o.in * o.out) {
            print("WRONG {s}: it is not in the small format\n", .{name});
            wrong += 1;
            continue;
        }
        const mine = m.rounded(o);
        var other: usize = 0;
        for (0..o.out) |row| {
            const by: load.F = if (o.length == model.no_param) 1 else m.params[o.length].w[row] / o.now[row];
            try c.read(place, row * o.in * 4, std.mem.sliceAsBytes(theirs[0..o.in]));
            var top: f32 = 0;
            for (theirs[0..o.in]) |y| top = @max(top, @abs(y));
            for (theirs[0..o.in], 0..) |y, k| {
                var one: [1]load.F = undefined;
                const p = mine.part(row, k, &one);
                if (!(@abs(p[0] * by - y) <= 0.01 * @abs(y) + 1e-6 * top)) other += 1;
            }
        }
        compared += 1;
        if (o.a != model.no_param) learned += 1;
        if (other * 1000 > o.in * o.out) {
            wrong += 1;
            print("WRONG {s}: {d} of {d} numbers differ\n", .{ name, other, o.in * o.out });
        }
    };
    print("{d} matrices compared, {d} of them with an adapter, {d} are other ones\n", .{ compared, learned, wrong });
    return compared > 0 and wrong == 0 and (whole or learned > 0);
}
