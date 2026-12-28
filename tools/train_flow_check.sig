//! Does an adapter for VoxCPM2 learn as it should? Both losses and all
//! gradients of a small made-up network against PyTorch's:
//!
//!   train_flow_check FOLDER
//!
//! tools/train_flow_reference.py writes the folder and calls this:
//!   network.safetensors   as VoxCPM2's model.safetensors, only smaller
//!   adapter.safetensors   with PEFT's names
//!   case.safetensors      factors, letters, sound [frames][256], voice [..][256],
//!                         times, dropped, noise [frames][256], scale
//!   wanted.safetensors    flow [1], stop [1], heard [frames][width], and a
//!                         gradient by each adapter's name
const std = @import("std");
const process = @import("sig_process");
const safetensors = @import("safetensors");
const train = @import("train");
const Pool = @import("task_pool").Pool;
const flow = train.speech_flow;
const files = train.files;
const print = std.debug.print;

const S = struct {
    var pool: Pool = .{};
    var memory: train.memory.Memory = .{};
    var n: flow.Network = undefined;
    var maps: [names.len]files.Map = @splat(.{});
    var infos: [names.len][512]safetensors.TensorInfo = undefined;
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
        o.* = switch (T) {
            f32, f64 => x,
            bool => x != 0,
            else => @intFromFloat(x),
        };
    }
    return out;
}
/// How far `have` is from `want`, as a part of its length. `by`: divided
/// first.
fn far(want: []const f32, have: []const f32, by: f64) !f64 {
    if (want.len != have.len) return error.OtherShape;
    var off: f64 = 0;
    var all: f64 = 0;
    for (want, have) |a, b| {
        const d = @as(f64, a) - b / by;
        off += d * d;
        all += @as(f64, a) * a;
    }
    return @sqrt(off / @max(all, 1e-300));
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
    const n = &S.n;
    const memory = &S.memory;
    const case = &index[2];
    const wanted = &index[3];
    try n.fill(memory, &S.pool, &index[0], try list(f64, case, "factors"));
    try n.finished(memory, &index[1]);
    const sound = try list(f32, case, "sound");
    const other = try list(f32, case, "voice");
    const frames = sound.len / flow.frame;
    const heard = try memory.take(f32, frames * n.wide);
    const voice = try memory.take(f32, other.len / flow.frame * n.wide);
    try n.hear(sound, heard);
    try n.hear(other, voice);
    const letters = try list(u32, case, "letters");
    const most = flow.length(letters.len, frames, voice.len / n.wide);
    const scale = (try list(f32, case, "scale"))[0];
    for (n.three(), [_]usize{ most, most, flow.seen * frames }) |m, tokens| {
        m.scale = scale;
        try m.prepare(memory, tokens, .on, true, false);
        m.renew();
    }
    var bench = try flow.Bench.init(n, memory, most, frames);
    bench.given = .{ .times = try list(f32, case, "times"), .dropped = try list(bool, case, "dropped"), .noise = try list(f32, case, "noise") };
    const hosts: flow.Three(train.model.Model(f32)) = .{ .base = &n.base, .residual = &n.residual, .painter = &n.painter };
    const item: flow.Item = .{ .letters = letters, .sound = sound, .heard = heard, .voice = voice };
    const count: f64 = @floatFromInt(frames);
    const loss = try bench.pass(hosts, &item, 0, &.{ .scale = 1 });
    var good = true;
    for ([_][]const u8{ "flow", "stop" }, [_]f64{ loss.flow / count, loss.stop / count }) |name, have| {
        const want: f64 = (try list(f32, wanted, name))[0];
        print("{s}: {d:.6} here, {d:.6} wanted\n", .{ name, have, want });
        good = good and @abs(have - want) <= 1e-4 * want;
    }
    const ear = try far(try list(f32, wanted, "heard"), heard, 1);
    print("what is heard: {d:.6} of its length away\n", .{ear});
    good = good and ear <= 1e-3;
    var worst: f64 = 0;
    var gradients: usize = 0;
    for (n.three()) |m| for (m.params) |*p| {
        const away = try far(try list(f32, wanted, p.name), p.g, count);
        // (a number that is none counts as wrong)
        if (!(away <= 3e-3)) {
            print("WRONG {s}: {d:.6} of its length away\n", .{ p.name, away });
            good = false;
        }
        worst = @max(worst, away);
        gradients += 1;
    };
    if (wanted.tensors.len != gradients + 3) return error.OtherAdapters;
    print("{d} gradients, the farthest {d:.6} of its length away\n", .{ gradients, worst });
    return good;
}
