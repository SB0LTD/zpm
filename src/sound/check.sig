//! Compares each part of the speech engine with numbers that
//! tools/sound_reference.py made from the same files:
//!
//!   sound_check MODEL_FOLDER REFERENCE_FOLDER [--card] [--eight] [part ...]
//!
//! Without --card the processor does all the work, with 32-bit products,
//! which takes some minutes and 8 GB. Prints a line for each number of parts,
//! and PASS or FAIL at the end.
const std = @import("std");
const process = @import("sig_process");
const sound = @import("sound_gen");
const Pool = @import("task_pool").Pool;
const gen = sound.gen;
const voice = sound.voice;

const Part = enum { tokens, times, coder, hear, read, paint, follow };
const text = "(A warm, slow voice)Hello there, it's 7 o'clock.";
const mixed = "\u{4f60}\u{597d}\u{4e16}\u{754c} \u{4eca}\u{5929} na\u{ef}ve \u{20ac}5 \u{1f600} <s> x  y";

const Static = struct {
    var speaker: sound.speaker.Speaker = undefined;
    var card: gen.device.Card = .{};
    var pool: Pool = .{};
    var argv: [32768]u8 = undefined;
    var folders: [2][1024]u8 = undefined;
    var a: [1 << 16]f32 = undefined;
    var b: [1 << 16]f32 = undefined;
    var c: [1 << 16]f32 = undefined;
};
var io: std.Io = undefined;
var failed = false;
var folder: []const u8 = "";

fn reference(name: []const u8, out: []f32) ![]f32 {
    var path: [1200]u8 = undefined;
    const full = try std.fmt.bufPrint(&path, "{s}/{s}.f32", .{ folder, name });
    const bytes = std.Io.Dir.cwd().readFile(io, full, std.mem.sliceAsBytes(out)) catch |err| {
        std.debug.print("the reference {s}: {t}\n", .{ full, err });
        return err;
    };
    return out[0 .. bytes.len / 4];
}
/// The length of the difference as a part of the length of the reference.
fn compare(name: []const u8, got: []const f32, limit: f64) !void {
    const want = try reference(name, &Static.b);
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
    const good = part <= limit;
    if (!good) failed = true;
    std.debug.print("{s}: off by {e:.2} (limit {e:.1}): {s}\n", .{ name, part, limit, if (good) "ok" else "WRONG" });
}
fn fetched(place: u64, n: usize) ![]f32 {
    const d = &Static.speaker.device;
    const mark = d.used;
    defer d.used = mark;
    const x = try d.take(n * 4);
    try d.run(.convert, n, .{ .p = .{ place, x, 0, 0, 0, 0 }, .n = .{ @intFromEnum(d.operand), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    const out = Static.a[0..n];
    try d.get(std.mem.sliceAsBytes(out), x);
    return out;
}
fn loading(_: *anyopaque, _: u64, _: u64) error{Cancelled}!void {}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    var on_card = false;
    var eight = false;
    var count: usize = 0;
    var folders: [2][]const u8 = undefined;
    var wanted: [8]Part = undefined;
    var wanted_n: usize = 0;
    var arguments = process.Argv_Iterator.init(init.minimal.args.vector, &Static.argv);
    _ = try arguments.next();
    while (try arguments.next()) |arg| {
        if (std.mem.eql(u8, arg, "--card")) {
            on_card = true;
        } else if (std.mem.eql(u8, arg, "--eight")) {
            eight = true;
        } else if (count < 2) {
            if (arg.len > Static.folders[0].len) return error.PathTooLong;
            @memcpy(Static.folders[count][0..arg.len], arg);
            folders[count] = Static.folders[count][0..arg.len];
            count += 1;
        } else {
            wanted[wanted_n] = std.meta.stringToEnum(Part, arg) orelse return error.UnknownPart;
            wanted_n += 1;
        }
    }
    if (count < 2) return error.MissingFolders;
    folder = folders[1];
    const all = wanted[0..wanted_n];
    try Static.pool.start(12);
    defer Static.pool.stop();
    var maps: [4]std.Io.File.MemoryMap = undefined;
    for ([_][]const u8{ "tokenizer.json", "config.json", "model.safetensors", "audiovae.pth" }, &maps) |name, *m| {
        var path: [1200]u8 = undefined;
        m.* = try gen.mapFile(io, try std.fmt.bufPrint(&path, "{s}/{s}", .{ folders[0], name }));
    }
    const s = &Static.speaker;
    s.lora.n = 0;
    if (on_card) try Static.card.open();
    defer if (on_card) Static.card.close();
    const memory: []align(4096) u8 = if (on_card) &.{} else try gen.System.take(8 << 30);
    s.open(.{ .tokenizer = maps[0].memory, .config = maps[1].memory, .model = maps[2].memory, .coder = maps[3].memory }, &Static.pool, if (on_card) &Static.card else null, memory, eight) catch |err| return trouble(err);
    defer s.close();
    std.debug.print("{d} MB for the model, {d} MB in all\n", .{ s.kept >> 20, s.whole >> 20 });
    var nothing: u8 = 0;
    const from = gen.device.now();
    s.load(.{ .context = &nothing, .say = &loading }) catch |err| return trouble(err);
    std.debug.print("loaded in {d} ms\n", .{(gen.device.now() - from) / 1_000_000});
    // Sixteen bits keep three digits, and errors add up over 28 layers.
    const loose: f64 = if (eight) 4 else 1;
    // (the parts build on each other: all before the last wanted one run)
    const last: usize = if (all.len == 0) 99 else @intFromEnum(all[all.len - 1]);
    for (std.enums.values(Part), 0..) |part, i| if (i <= last) {
        const start = gen.device.now();
        check(part, on_card, loose) catch |err| return trouble(err);
        std.debug.print("  {t}: {d} ms\n", .{ part, (gen.device.now() - start) / 1_000_000 });
    };
    std.debug.print("{s}; at most {d} MB in use\n", .{ if (failed) "FAIL" else "PASS", s.device.peak >> 20 });
    return @intFromBool(failed);
}
fn trouble(err: anyerror) anyerror {
    var room: [1400]u8 = undefined;
    std.debug.print("{t}: {s} {s}\n", .{ err, gen.weights.file_name, gen.weights.misfit });
    if (Static.card.context != null) std.debug.print("{s}\n", .{Static.card.trouble(&room)});
    return err;
}

fn check(part: Part, on_card: bool, loose: f64) !void {
    const s = &Static.speaker;
    const m = &s.model;
    const d = &s.device;
    const S = struct {
        var ids: [256]u32 = undefined;
        var room: [256]u32 = undefined;
        var n: usize = 0;
    };
    switch (part) {
        .tokens => for ([_][2][]const u8{ .{ "tokens_mixed", mixed }, .{ "tokens", text } }) |x| {
            const got = try s.tokenizer.encode(x[1], S.ids[2..], &S.room);
            S.n = got.len;
            for (got, Static.a[0..got.len]) |id, *v| v.* = @floatFromInt(id);
            try compare(x[0], Static.a[0..got.len], 0);
        },
        .times => {
            const steps = sound.brain.Steps.of(10);
            for (0..10) |i| Static.a[2 * i ..][0..2].* = .{ steps.time[i], steps.far[i] };
            try compare("times", Static.a[0..20], 0);
        },
        .coder => {
            const frames = try reference("frames", &Static.c);
            const got = try s.play(&.{}, frames, &Static.a);
            try compare("sound", got, 1e-3);
            const spoken = try reference("spoken", &Static.c);
            const Whole = struct {
                x: []const f32,
                pub fn read(w: @This(), start: usize, out: []f32) void {
                    @memcpy(out, w.x[start..][0..out.len]);
                }
            };
            try compare("latents", try s.listen(Whole{ .x = spoken }, spoken.len, false, &Static.a), 1e-3);
        },
        .hear => {
            const frames = try reference("frames", &Static.c);
            const mark = d.used;
            defer d.used = mark;
            const x = try d.take(frames.len * 4);
            const out = try d.take(2 * 2048 * 4);
            try s.sound.send(x, frames);
            try m.hear(2, x, out);
            const got = Static.a[0 .. 2 * 2048];
            try d.get(std.mem.sliceAsBytes(got), out);
            try compare("heard", got, if (on_card) 2e-2 else 1e-3);
        },
        .read => {
            const frames = try reference("frames", &Static.c);
            S.ids[0] = 103;
            S.ids[1] = 104;
            S.ids[2 + S.n] = 101;
            try m.read(&.{ .{ .words = S.ids[0..1] }, .{ .sound = frames }, .{ .words = S.ids[1 .. 3 + S.n] } });
            try compare("base", try fetched(m.state, 2048), (if (on_card) @as(f64, 4e-2) else 2e-3) * loose);
            try compare("residual", try fetched(m.residual_said, 2048), (if (on_card) @as(f64, 5e-2) else 3e-3) * loose);
        },
        .paint, .follow => {
            const limit = (if (on_card) @as(f64, 5e-2) else 5e-3) * loose;
            const far = (if (on_card) @as(f64, 0.25) else 3e-2) * @min(loose, 2);
            const next = part == .follow;
            if (next) {
                try m.follow();
                // A step taken the other way at the rounding is a ninth.
                try compare("base_next", try fetched(m.state, 2048), far);
                try compare("residual_next", try fetched(m.residual_said, 2048), far);
            }
            const noise = try reference("noise", &Static.c);
            try m.prepare(10);
            var out: [voice.frame_values]f32 = undefined;
            const from: usize = if (next) voice.frame_values else 0;
            _ = try m.paint(noise[from..][0..voice.frame_values], 2, &out);
            try compare(if (next) "painted_next" else "painted", &out, if (next) far else limit);
        },
    }
}
