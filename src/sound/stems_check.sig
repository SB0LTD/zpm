//! Compares each step of taking a recording apart with numbers that
//! tools/stems_reference.py made from the same file:
//!
//!   stems_check MODEL_FOLDER REFERENCE_FOLDER [--card] [part ...]
//!
//! The folder has MelBandRoformer.ckpt (voice) or model.safetensors (four
//! parts). Without --card the processor does all the work. Prints a line for
//! each result, and PASS or FAIL at the end; a part that compared nothing is
//! a failure. Any part runs alone.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const separator = sound.separator;
const waves = separator.waves;
const former = separator.former;

const Part = enum { waves, bands, layers, factors, sound, whole };

/// Room for the rows of a picture of a second or two, with what is behind them.
const most = 8 << 20;
const Static = struct {
    var maker: separator.Separator = .{};
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [most]f32 = undefined;
    var parts: [4][2][1 << 18]f32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
/// Comparisons made.
var compared: usize = 0;
var folder: []const u8 = "";

fn reference(name: []const u8, out: []f32) ![]f32 {
    var path: [1200]u8 = undefined;
    const full = try std.fmt.bufPrint(&path, "{s}/{s}.f32", .{ folder, name });
    const bytes = std.Io.Dir.cwd().readFile(io, full, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ full, err });
        return err;
    };
    if (bytes.len == 0 or bytes.len == out.len * 4) {
        std.debug.print("the reference {s} is empty or too long\n", .{full});
        return error.BadReference;
    }
    return out[0 .. bytes.len / 4];
}
/// The length of the difference as a part of the length of the reference, or
/// of `against` if that is more: a part that is nearly silent is measured
/// against the recording.
fn compare(name: []const u8, got: []const f32, against: f64, limit: f64) !void {
    const want = try reference(name, &Static.want);
    compared += 1;
    if (got.len != want.len) {
        std.debug.print("{s}: {d} numbers, {d} expected\n", .{ name, got.len, want.len });
        failed = true;
        return;
    }
    var off: f64 = 0;
    for (got, want) |g, w| off += (@as(f64, g) - w) * (@as(f64, g) - w);
    const whole = @max(against, length(want));
    const part = @sqrt(off) / @max(whole, 1e-30);
    // (written so that what is no number fails; a reference of zeros says
    // nothing)
    const good = part <= limit and length(want) > 0;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}
fn length(x: []const f32) f64 {
    var sum: f64 = 0;
    for (x) |v| sum += @as(f64, v) * v;
    return @sqrt(sum);
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: std.EnumSet(Part) = .empty;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (count < 2) {
            if (arg.len > Static.folders[0].len) return error.PathTooLong;
            @memcpy(Static.folders[count][0..arg.len], arg);
            folders[count] = Static.folders[count][0..arg.len];
            count += 1;
        } else wanted.insert(std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart);
    }
    if (count < 2) return error.MissingFolders;
    folder = folders[1];
    try Static.pool.start(12);
    defer Static.pool.stop();
    var model: former.Model = .voice;
    const map = for (std.enums.values(former.Model)) |m| {
        var path: [1200]u8 = undefined;
        model = m;
        break gen.mapFile(io, try std.fmt.bufPrint(&path, "{s}/{s}", .{ folders[0], former.Config.of(m).file })) catch continue;
    } else return error.NoModel;
    const m = &Static.maker;
    m.read(model, map.memory) catch |err| return trouble(err);
    const piece = try reference("in_piece", &Static.in);
    m.piece = piece.len / 2;
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const need = m.need(&Static.pool, on_card) catch |err| return trouble(err);
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(@intCast(need));
    const here = try gen.System.take(m.needHere());
    const from = gen.device.now();
    m.begin(&Static.pool, if (on_card) &Static.card else null, memory, here, null, .{}) catch |err| return trouble(err);
    defer m.end();
    const weights = m.device.used;
    std.debug.print("{t}: loaded in {d} ms: {d} MB of weights, {d} MB set aside, {d} MB here\n", .{ model, (gen.device.now() - from) / 1_000_000, weights >> 20, need >> 20, here.len >> 20 });
    for (std.enums.values(Part)) |part| {
        if (wanted.count() != 0 and !wanted.contains(part)) continue;
        const start = gen.device.now();
        const before = compared;
        check(m, part, on_card) catch |err| return trouble(err);
        if (compared == before) {
            failed = true;
            std.debug.print("{t}: nothing was compared: WRONG\n", .{part});
        }
        if (m.device.used != weights) {
            failed = true;
            std.debug.print("{t}: memory was not given back: WRONG\n", .{part});
        }
        std.debug.print("  {t}: {d} ms\n", .{ part, (gen.device.now() - start) / 1_000_000 });
    }
    if (compared == 0) failed = true;
    std.debug.print("{s}: {d} comparisons; at most {d} MB in use beside the weights\n", .{ if (failed) "FAIL" else "PASS", compared, (m.device.peak - weights) >> 20 });
    return @intFromBool(failed);
}
fn trouble(err: anyerror) anyerror {
    var room: [1400]u8 = undefined;
    std.debug.print("{t}: {s} {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
    if (Static.card.context != null) std.debug.print("{s}\n", .{Static.card.trouble(&room)});
    return err;
}

/// Left, then right, into `desk.sound`. Returns its length.
fn begin(m: *separator.Separator) !f64 {
    const x = try reference("in_piece", &Static.in);
    const n = x.len / 2;
    @memcpy(m.desk.sound[0], x[0..n]);
    @memcpy(m.desk.sound[1], x[n..]);
    return length(x);
}
fn check(m: *separator.Separator, part: Part, on_card: bool) !void {
    const pool = &Static.pool;
    const got = &Static.got;
    const f = &m.former;
    const d = &m.desk;
    const rows = d.waves.len;
    const lines = f.bands.n + f.c.extra;
    const grid: usize = @intCast(lines * (rows + f.c.extra) * f.c.wide);
    // f32 in the files and on the processor; f16 for products on the card.
    const limit: f64 = if (on_card) 2e-2 else 1e-3;
    const loud = try begin(m);
    if (part != .waves) {
        // What went in for the reference, not what was made here.
        const x = try reference("waves", &Static.in);
        if (x.len != rows * waves.bins * 4) return error.BadReference;
        @memcpy(@as([*]f32, @ptrCast(d.waves.ptr))[0..x.len], x);
        f.prepare(pool, d.waves, d.read);
    }
    switch (part) {
        .waves => {
            waves.forward(pool, .{ d.sound[0], d.sound[1] }, f.c.hop, d.waves);
            try compare("waves", @as([*]const f32, @ptrCast(d.waves.ptr))[0 .. rows * waves.bins * 4], 0, 1e-5);
        },
        .bands => {
            try f.think(&m.hand, rows, d.read, 0, got);
            try compare("rows_0", got[0..grid], 0, limit);
        },
        .layers => {
            try f.think(&m.hand, rows, d.read, 1, got);
            try compare("rows_1", got[0..grid], 0, limit);
            try f.think(&m.hand, rows, d.read, f.c.depth, got);
            try compare("rows_all", got[0..grid], 0, limit);
        },
        .factors => {
            try f.think(&m.hand, rows, d.read, null, d.factors);
            try compare("factors", d.factors, 0, limit);
        },
        .sound => {
            const x = try reference("factors", &Static.in);
            if (x.len != d.factors.len) return error.BadReference;
            @memcpy(d.factors, x);
            const n = m.piece;
            for (f.c.parts, 0..) |name, i| {
                m.make(i);
                @memcpy(got[0..n], d.made[0]);
                @memcpy(got[n .. 2 * n], d.made[1]);
                var room: [32]u8 = undefined;
                try compare(try std.fmt.bufPrint(&room, "piece_{t}", .{name}), got[0 .. 2 * n], loud, 1e-4);
            }
        },
        .whole => {
            const x = try reference("in_sound", &Static.in);
            const n = x.len / 2;
            if (n > Static.parts[0][0].len) return error.BadReference;
            recorded = n;
            var held: separator.Held = .{ .sound = .{ x[0..n], x[n..] } };
            try m.split(held.recording(), separator.usual_overlap, null, .{ .context = m, .take = &keep });
            for (f.c.parts, 0..) |name, i| {
                @memcpy(got[0..n], Static.parts[i][0][0..n]);
                @memcpy(got[n .. 2 * n], Static.parts[i][1][0..n]);
                var room: [32]u8 = undefined;
                try compare(try std.fmt.bufPrint(&room, "whole_{t}", .{name}), got[0 .. 2 * n], length(x), limit);
            }
        },
    }
}
/// Samples of the recording that `keep` is given parts of.
var recorded: usize = 0;
fn keep(_: *anyopaque, part: usize, from: usize, made: [2][]const f32, heard: [2][]const f32) error{Cancelled}!void {
    for (&Static.parts[part], made) |*to, x| @memcpy(to[from..][0..x.len], x);
    // The recording comes along, from the same place.
    const x = &Static.in;
    for (heard, 0..) |y, ear| if (!std.mem.eql(f32, y, x[ear * recorded + from ..][0..y.len])) {
        failed = true;
        std.debug.print("the recording that comes along is not the one that went in: WRONG\n", .{});
    };
}
