//! Does an adapter for speech learn as it should? The loss and the gradients
//! of a small made-up network against PyTorch's:
//!
//!   train_speech_check FOLDER
//!
//! tools/train_speech_reference.py writes the folder and calls this:
//!   network.safetensors   as t3_cfg.safetensors, only smaller
//!   adapter.safetensors   with PEFT's names
//!   case.safetensors      voice [33][width], letters, numbers, intensity, scale
//!   wanted.safetensors    loss [1], and a gradient by each adapter's name
const std = @import("std");
const process = @import("sig_process");
const safetensors = @import("safetensors");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const speech = train.speech_model;
const files = train.files;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var m: train.model.Model(f32) = undefined;
    var tables: speech.Tables = .{};
    var maps: [names.len]files.Map = @splat(.{});
    var infos: [names.len][256]safetensors.TensorInfo = undefined;
    var folder: [2048]u8 = undefined;
};
const names = [_][]const u8{ "network.safetensors", "adapter.safetensors", "case.safetensors", "wanted.safetensors" };

pub fn main(init: std.process.Init) u8 {
    const good = run(init) catch |e| blk: {
        print("{t}: {s}\n", .{ e, files.trouble });
        break :blk false;
    };
    print("{s}\n", .{if (good) "PASS" else "FAIL"});
    return @intFromBool(!good);
}
fn list(comptime T: type, f: *const safetensors.Index, name: []const u8) ![]T {
    const t = f.view(name) orelse return error.TensorMissing;
    const out = try S.memory.take(T, t.info.size);
    for (out, 0..) |*o, i| {
        const x = try t.floatAt(i);
        o.* = if (T == f32) x else @intFromFloat(x);
    }
    return out;
}
fn run(init: std.process.Init) !bool {
    var buffer: [8192]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    const arg = try argv.next() orelse return error.WrongArguments;
    if (arg.len > S.folder.len) return error.WrongArguments;
    @memcpy(S.folder[0..arg.len], arg);
    try S.pool.start(4);
    defer S.pool.stop();
    defer S.memory.close();
    defer for (&S.maps) |*x| x.close();
    var index: [names.len]safetensors.Index = undefined;
    for (names, &S.maps, &S.infos, &index) |name, *map, *infos, *o| {
        var b: [4096]u8 = undefined;
        map.* = try files.Map.open(try files.join(&b, S.folder[0..arg.len], name));
        o.* = try safetensors.Index.parse(map.bytes, infos);
    }
    const m = &S.m;
    const memory = &S.memory;
    const case = &index[2];
    const wanted = &index[3];
    try speech.fill(m, &S.tables, memory, &S.pool, &index[0]);
    try speech.finished(m, memory, &index[1]);
    m.scale = (try list(f32, case, "scale"))[0];
    const item: speech.Item = .{
        .voice = try list(f32, case, "voice"),
        .letters = try list(u16, case, "letters"),
        .numbers = try list(u16, case, "numbers"),
        .intensity = (try list(f32, case, "intensity"))[0],
    };
    const most = speech.length(item.letters.len, item.numbers.len);
    try m.prepare(memory, most, .on, true, false);
    m.renew();
    var bench = try speech.Bench.init(memory, most, S.tables.width);
    const line = bench.line(&S.tables, &item);
    const count: f64 = @floatFromInt(item.numbers.len + 1);
    // As a run does it: the sum of the losses first, their mean at the end.
    const loss = try m.train(&line, &.{ .scale = 1 }) / count;
    const want: f64 = (try list(f32, wanted, "loss"))[0];
    var good = @abs(loss - want) <= 1e-4 * want;
    print("loss: {d:.6} here, {d:.6} wanted\n", .{ loss, want });
    if (wanted.tensors.len != m.params.len + 1) return error.OtherAdapters;
    var worst: f64 = 0;
    for (m.params) |*p| {
        const g = try list(f32, wanted, p.name);
        if (g.len != p.g.len) return error.OtherShape;
        var off: f64 = 0;
        var all: f64 = 0;
        for (g, p.g) |a, b| {
            const d = @as(f64, a) - b / count;
            off += d * d;
            all += @as(f64, a) * a;
        }
        const far = @sqrt(off / @max(all, 1e-300));
        // (a number that is none counts as wrong)
        if (!(far <= 2e-3)) {
            print("WRONG {s}: {d:.6} of its length away\n", .{ p.name, far });
            good = false;
        }
        worst = @max(worst, far);
    }
    print("{d} gradients, the farthest {d:.6} of its length away\n", .{ m.params.len, worst });
    return good;
}
