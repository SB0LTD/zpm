//! Compares each part of the engine that changes voices with numbers that
//! tools/voices_reference.py made from the same file:
//!
//!   voices_check MODEL_FOLDER REFERENCE_FOLDER [--card] [part ...]
//!
//! Without --card the processor does all the work. Prints a line for each
//! result, and PASS or FAIL at the end; a part that compared nothing is a
//! failure. The parts do not build on each other: any of them runs alone.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const converter = sound.converter;
const ears = converter.ears;
const listener = converter.listener;
const likeness = converter.likeness;
const flow = converter.flow;
const throat = converter.throat;

const Part = enum { hear, listen, know, read, paint, pitch, speak };

const most = 1 << 20;
const Static = struct {
    var maker: converter.Converter = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var want: [most]f32 = undefined;
    var got: [most]f32 = undefined;
    var in: [4][most]f32 = undefined;
    var ids: [flow.most]u16 = undefined;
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
/// The length of the difference as a part of the length of the reference.
fn compare(name: []const u8, got: []const f32, limit: f64) !void {
    const want = try reference(name, &Static.want);
    compared += 1;
    if (got.len != want.len) {
        std.debug.print("{s}: {d} numbers, {d} expected\n", .{ name, got.len, want.len });
        failed = true;
        return;
    }
    var off: f64 = 0;
    var whole: f64 = 0;
    for (got, want) |g, w| {
        off += (@as(f64, g) - w) * (@as(f64, g) - w);
        whole += @as(f64, w) * w;
    }
    const part = @sqrt(off / @max(whole, 1e-30));
    // (written so that what is no number fails; a reference of zeros says
    // nothing)
    const good = part <= limit and whole > 0;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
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
    var path: [1200]u8 = undefined;
    const map = try gen.mapFile(io, try std.fmt.bufPrint(&path, "{s}/s3gen.safetensors", .{folders[0]}));
    const m = &Static.maker;
    m.* = .{};
    m.read(map.memory) catch |err| return trouble(err);
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const need = m.need(&Static.pool, on_card) catch |err| return trouble(err);
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(@intCast(need));
    const from = gen.device.now();
    m.begin(&Static.pool, if (on_card) &Static.card else null, memory, null, .{}) catch |err| return trouble(err);
    defer m.end();
    const weights = m.device.used;
    std.debug.print("loaded in {d} ms: {d} MB of weights, {d} MB set aside\n", .{ (gen.device.now() - from) / 1_000_000, weights >> 20, need >> 20 });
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

const Whole = struct {
    x: []const f32,
    pub fn at(w: @This(), i: usize) f32 {
        return w.x[i];
    }
    pub fn read(w: *@This(), start: usize, out: []f32) void {
        @memcpy(out, w.x[start..][0..out.len]);
    }
};

fn check(m: *converter.Converter, part: Part, on_card: bool) !void {
    const h = &m.hand;
    const pool = &Static.pool;
    const got = &Static.got;
    // f32 in the file and on the processor; f16 for products on the card.
    const limit: f64 = if (on_card) 2e-2 else 1e-3;
    switch (part) {
        .hear => {
            const low = try reference("in_low", &Static.in[0]);
            const rows = low.len / ears.listener_hop;
            const x = got[0 .. rows * ears.listener_pitches];
            ears.listenerRows(pool, Whole{ .x = low }, low.len, 0, &m.filters, x);
            ears.listenerScale(x, std.mem.max(f32, x));
            try compare("listener_rows", x, 1e-3);
            const count = ears.likenessCount(low.len);
            ears.likenessRows(pool, low, got[0 .. count * ears.pitches]);
            try compare("likeness_rows", got[0 .. count * ears.pitches], 1e-3);
            const high = try reference("in_high", &Static.in[1]);
            const n = high.len / ears.hop * ears.pitches;
            ears.painterRows(pool, high, got[0..n]);
            try compare("painter_rows", got[0..n], 1e-3);
        },
        .listen => {
            const rows = try reference("listener_rows", &Static.in[0]);
            const n = listener.Listener.count(rows.len / ears.listener_pitches);
            const ids = try m.listener.hear(h, rows, got[0 .. n * 8], &Static.ids);
            try compare("listener_values", got[0 .. n * 8], limit);
            // A value on the edge of two steps may fall to either side with
            // 16 bits: each of the eight is compared by itself.
            const want = try reference("listener_numbers", &Static.want);
            if (want.len != n) return error.BadReference;
            var same: usize = 0;
            for (ids, want) |a, b| {
                var x: u32 = a;
                var y: u32 = @intFromFloat(b);
                for (0..8) |_| {
                    same += @intFromBool(x % 3 == y % 3);
                    x /= 3;
                    y /= 3;
                }
            }
            const least = if (on_card) 8 * n - @max(2, n / 8) else 8 * n;
            compared += 1;
            if (same < least) failed = true;
            std.debug.print("listener_numbers: {d} of {d} steps the same (at least {d}): {s}\n", .{ same, 8 * n, least, if (same < least) "WRONG" else "ok" });
            // The same way from the sound, through the windows.
            const low = try reference("in_low", &Static.in[0]);
            var whole: Whole = .{ .x = low };
            const heard = try m.listen(&whole, low.len, null, &Static.ids);
            var other: usize = 0;
            for (heard, want) |a, b| other += @intFromBool(a != @as(u16, @intFromFloat(b)));
            compared += 1;
            const may: usize = if (on_card) n / 8 + 2 else 1;
            if (heard.len != n or other > may) failed = true;
            std.debug.print("numbers from sound: {d} of {d} differ (at most {d}): {s}\n", .{ other, n, may, if (other > may) "WRONG" else "ok" });
        },
        .know => {
            const rows = try reference("likeness_rows", &Static.in[0]);
            try m.likeness.know(h, rows, got[0..likeness.values]);
            try compare("likeness", got[0..likeness.values], limit);
            m.colour.of(got[0..likeness.values], got[likeness.values..][0..flow.pitches]);
            try compare("colour", got[likeness.values..][0..flow.pitches], limit);
        },
        .read => {
            const numbers = try reference("in_numbers", &Static.in[0]);
            for (numbers, Static.ids[0..numbers.len]) |x, *id| id.* = @intFromFloat(x);
            const ids = Static.ids[0..numbers.len];
            for ([_]usize{ 0, flow.ahead }, [_][]const u8{ "rough", "rough_ahead" }) |after, name| {
                const mark = m.device.used;
                defer m.device.used = mark;
                const n = (ids.len - after) * flow.rows_each * flow.pitches;
                const out = try m.device.take(n * 4);
                try m.reader.read(h, ids, after, out);
                try m.device.get(std.mem.sliceAsBytes(got[0..n]), out);
                try compare(name, got[0..n], limit);
            }
        },
        .paint => {
            const rough = try reference("rough", &Static.in[0]);
            const colour = try reference("in_colour", &Static.in[1]);
            if (colour.len != flow.pitches) return error.BadReference;
            const there = try reference("in_there", &Static.in[2]);
            const noise = try reference("in_noise", &Static.in[3]);
            for ([_]usize{ 1, 3 }, [_]f32{ 0, 0.7 }, [_][]const u8{ "painted_once", "painted" }) |steps, guidance, name| {
                const x = got[0..noise.len];
                @memcpy(x, noise);
                try m.painter.paint(h, &.{ .rough = rough, .voice = colour[0..flow.pitches], .there = there, .guidance = guidance, .steps = steps }, x);
                try compare(name, x, limit);
            }
            // The voice's half of the guidance stronger than the words'.
            var plain: [flow.pitches]f32 = undefined;
            const mean: [likeness.values]f32 = @splat(0);
            m.colour.middle(&mean, &plain);
            const x = got[0..noise.len];
            @memcpy(x, noise);
            try m.painter.paint(h, &.{ .rough = rough, .voice = colour[0..flow.pitches], .there = there, .guidance = 0.7, .similarity = 1.5, .clarity = 0.5, .plain = &plain, .steps = 3 }, x);
            try compare("painted_apart", x, limit);
        },
        .pitch => {
            const rows = try reference("in_rows", &Static.in[0]);
            const n = rows.len / flow.pitches;
            try m.throat.pitch(h, rows, got[0..n]);
            try compare("pitch", got[0..n], limit);
        },
        .speak => {
            const hz = try reference("in_hz", &Static.in[1]);
            var source = m.throat.source;
            source.hiss = false;
            source.begin(0);
            source.begins = @splat(0);
            for (hz, 0..) |x, i| source.row(x, i, got[i * throat.frame ..][0..throat.frame]);
            try compare("tone", got[0 .. hz.len * throat.frame], 1e-3);
            const rows = try reference("in_rows", &Static.in[0]);
            const tone = try reference("tone", &Static.in[1]);
            try m.throat.make(h, rows, tone, got[0..tone.len]);
            try compare("sound", got[0..tone.len], if (on_card) 3e-2 else 2e-3);
        },
    }
}
