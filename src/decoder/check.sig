//! Checks a model file by numbers, for tools/decoder_test.py and by hand:
//!
//!   check MODEL tokens FILE         the tokens of a text file
//!   check MODEL scores FILE IDS..   scores after each token, as f32, to FILE
//!   check MODEL same                read at once, in parts and one by one
//!                                   gives the same
//!   check MODEL near                the fast paths against f32
//!   check MODEL speed [N]           tokens a second, with N tokens read
//!
//! `--exact`, `--threads N` and `--context N` go in front of the rest.
const std = @import("std");
const process = @import("sig_process");
const stdio = @import("engine_stdio");
const decoder = @import("decoder");
const engine = decoder.engine;

var e: engine.Engine = .{};
var ids: [1 << 16]u32 = undefined;
var text: [1 << 20]u8 = undefined;

/// One argument at a time stands in a buffer; those that stay are copied.
const Arguments = struct {
    var buffer: [32768]u8 = undefined;
    var kept: [8192]u8 = undefined;
    it: process.Argv_Iterator,
    used: usize = 0,

    fn next(a: *Arguments) ?[]const u8 {
        return (a.it.next() catch null) orelse return null;
    }
    fn keep(a: *Arguments) ?[]const u8 {
        const s = a.next() orelse return null;
        if (s.len > kept.len - a.used) return null;
        @memcpy(kept[a.used..][0..s.len], s);
        a.used += s.len;
        return kept[a.used - s.len .. a.used];
    }
};
const Quiet = struct {
    pub fn at(_: Quiet, _: f32) !void {}
};

/// Any tokens will do where only two ways are compared.
fn fill(n: usize) []const u32 {
    var random = std.Random.DefaultPrng.init(5);
    for (ids[0..n]) |*t| t.* = random.random().uintLessThan(u32, @intCast(e.text.texts.len));
    return ids[0..n];
}
fn read(tokens: []const u32, step: usize) void {
    var at: usize = 0;
    while (at < tokens.len) {
        const n = @min(step, tokens.len - at);
        e.decoder.read(tokens[at..][0..n], at, engine.Never{}, null) catch unreachable;
        at += n;
    }
}
/// The largest difference, as a share of the spread of the scores.
fn apart(a: []const f32, b: []const f32) f64 {
    var worst: f64 = 0;
    var sum: f64 = 0;
    var square: f64 = 0;
    for (a, b) |x, y| {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return std.math.inf(f64);
        worst = @max(worst, @abs(@as(f64, x) - y));
        sum += x;
        square += @as(f64, x) * x;
    }
    const n: f64 = @floatFromInt(a.len);
    return worst / @sqrt(square / n - (sum / n) * (sum / n));
}

pub fn main(init: std.process.Init) !u8 {
    var args: Arguments = .{ .it = .init(init.minimal.args.vector, &Arguments.buffer) };
    _ = args.next();
    const path = args.keep() orelse return 2;
    var options: engine.Options = .{ .threads = 16, .context = 2048 };
    const what = while (args.keep()) |a| {
        if (std.mem.eql(u8, a, "--exact")) options.exact = true else if (std.mem.eql(u8, a, "--threads")) {
            options.threads = try std.fmt.parseInt(usize, args.next().?, 10);
        } else if (std.mem.eql(u8, a, "--context")) {
            options.context = try std.fmt.parseInt(usize, args.next().?, 10);
        } else break a;
    } else return 2;
    const io = init.io;
    e.open(io, path, options, Quiet{}) catch {
        std.debug.print("{s}\n", .{e.problem()});
        return 1;
    };
    defer e.close(io);
    var out_buf: [64 << 10]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};
    const cwd = std.Io.Dir.cwd();
    const scores = &e.decoder;

    if (std.mem.eql(u8, what, "tokens")) {
        const all = try cwd.readFile(io, args.next().?, &text);
        const n = try e.text.encode(all, &ids);
        for (ids[0..n]) |t| try out.print("{d} ", .{t});
        try out.print("\n", .{});
        // And back.
        var same = true;
        var at: usize = 0;
        e.text.first = true;
        for (ids[0..n]) |t| {
            var b: [512]u8 = undefined;
            const s = e.text.decode(t, &b);
            if (!std.mem.startsWith(u8, all[at..], s)) same = false;
            at = @min(all.len, at + s.len);
        }
        try out.print("{s}\n", .{if (same and at == all.len) "back the same" else "not the same back"});
        return 0;
    }
    if (std.mem.eql(u8, what, "scores")) {
        const to = args.keep().?;
        var n: usize = 0;
        while (args.next()) |a| : (n += 1) ids[n] = try std.fmt.parseInt(u32, a, 10);
        const size = e.model.vocabulary;
        var region = try @import("page_region").reserve(4 * size * n);
        defer region.close();
        const all = try region.view(f32, 0, size * n);
        var at: usize = 0;
        while (at < n) {
            const k = @min(decoder.decoder.batch, n - at);
            try scores.read(ids[at..][0..k], at, engine.Never{}, all[at * size ..][0 .. k * size]);
            at += k;
        }
        try cwd.writeFile(io, .{ .sub_path = to, .data = region.bytes[0 .. 4 * size * n] });
        return 0;
    }
    if (std.mem.eql(u8, what, "same")) {
        const tokens = fill(200);
        const Keep = struct {
            var first: [engine.most_vocabulary]f32 = undefined;
        };
        const first = Keep.first[0..e.model.vocabulary];
        read(tokens, 128);
        @memcpy(first, scores.logits);
        var worst: f64 = 0;
        for ([_]usize{ 1, 7, 64 }) |step| {
            read(tokens, step);
            worst = @max(worst, apart(first, scores.logits));
        }
        // And after a part of it was overwritten by another text.
        for (ids[150..200]) |*t| t.* ^= 1;
        read(tokens, 128);
        for (ids[150..200]) |*t| t.* ^= 1;
        scores.read(tokens[150..200], 150, engine.Never{}, null) catch unreachable;
        worst = @max(worst, apart(first, scores.logits));
        try out.print("same: at most {e:.2} apart: {s}\n", .{ worst, if (worst < 1e-5) "PASS" else "FAIL" });
        return @intFromBool(worst >= 1e-5);
    }
    if (std.mem.eql(u8, what, "near")) {
        const tokens = fill(100);
        const Keep = struct {
            var first: [engine.most_vocabulary]f32 = undefined;
        };
        read(tokens, 100);
        const first = Keep.first[0..e.model.vocabulary];
        @memcpy(first, scores.logits);
        e.decoder.engine.exact = true;
        read(tokens, 100);
        const worst = apart(scores.logits, first);
        try out.print("near: at most {e:.2} apart: {s}\n", .{ worst, if (worst < 0.35) "PASS" else "FAIL" });
        return @intFromBool(worst >= 0.35);
    }
    if (std.mem.eql(u8, what, "speed")) {
        const n = if (args.next()) |a| try std.fmt.parseInt(usize, a, 10) else 512;
        var clock = try stdio.Host.open();
        const tokens = fill(n + 32);
        read(tokens[0..@min(n, 128)], 128);
        const a = clock.nowNs();
        read(tokens[0..n], 128);
        const b = clock.nowNs();
        for (0..32) |i| scores.read(tokens[n + i ..][0..1], n + i, engine.Never{}, null) catch unreachable;
        const c = clock.nowNs();
        try out.print("{d} threads: reads {d:.0} tokens/s, writes {d:.1} tokens/s\n", .{ options.threads, @as(f64, @floatFromInt(n)) * 1e9 / @as(f64, @floatFromInt(b - a)), 32e9 / @as(f64, @floatFromInt(c - b)) });
        return 0;
    }
    return 2;
}
