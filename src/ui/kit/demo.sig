//! The kit's OpenGL check: opens a window behind all others that never takes
//! the keyboard, draws the demo page with the OpenGL back end, reads the
//! frame from the back buffer, compares it with the software back end's and
//! exits by itself. Usage: demo <path prefix for the pictures>
//! Exit code 0: they agree.

const std = @import("std");
const kit = @import("ui_kit");
const app = @import("app_window");
const w32 = @import("win32");
const mac = @import("builtin").os.tag == .macos;

const MAX = 3000 * 2100 * 4;

const S = struct {
    var window: app.Window = undefined;
    var transfer: [65536]u8 = undefined;
    var text: kit.text.System = undefined;
    var list: kit.canvas.Storage(.{}) = .{};
    var images: kit.canvas.Images = .{};
    var pictures: kit.demo_page.Pictures = undefined;
    var gl: kit.canvas_gl.Backend = undefined;
    var plain: kit.canvas_gl.Backend = undefined;
    var hard_px: [MAX]u8 = undefined;
    var soft_px: [MAX]u8 = undefined;
    var fallback: [MAX]u8 = undefined;
    var png: [MAX + (1 << 20)]u8 = undefined;
};

/// Channel steps (of 255) two pictures may differ by: every layer under a
/// pixel may round the other way.
const TOLERANCE = 4;

pub fn main() !void {
    const w = &S.window;
    try w.open(.{
        .class_name = w32.L("ZpmKitDemo"),
        .title = "zpm kit demo",
        .width = kit.demo_page.WIDTH,
        .height = kit.demo_page.HEIGHT,
        .behind = true,
        .no_activate = true,
        .vsync = false,
        .transfer = &S.transfer,
    });
    defer w.close();
    try w.makeCurrent();
    try S.text.init();
    try S.pictures.init(&S.images);
    S.gl.init(&S.fallback);
    defer S.gl.deinit();
    std.debug.print("{d}x{d} scale {d}, shaders: {}\n{s}", .{ w.width, w.height, w.scale, S.gl.accelerated(), S.gl.log[0..S.gl.log_len] });
    if (!S.gl.accelerated()) return error.NoShaders;

    var worst: u32 = 0;
    var strays: usize = 0;
    // Three frames: the second changes a picture and adds glyphs, the third
    // goes through the path without shaders.
    for (0..3) |frame| {
        app.pump(0);
        while (w.next()) |_| {}
        if (frame == 1) {
            for (&S.pictures.photo_px, 0..) |*p, i| {
                if (i % 4 != 3) p.* = 255 - p.*;
            }
            try S.images.touch(S.pictures.photo);
        }
        S.text.beginFrame();
        var l = S.list.list();
        try l.begin(w.width, w.height, w.scale);
        try kit.demo_page.draw(&l, &S.text, &S.pictures);
        if (frame == 1) _ = try S.text.draw(&l, 700, 680, "second frame, new glyphs: Qß%&", .{ .size = 17 }, .{ 1, 1, 1, 1 });
        try l.end();
        const start = ticks();
        const b = if (frame < 2) &S.gl else blk: {
            S.plain.init(&S.fallback);
            S.plain.deinit();
            break :blk &S.plain;
        };
        try b.render(&l, &S.images, &S.text.atlas, kit.glass.Theme.canvas);
        const size = @as(usize, w.width) * w.height * 4;
        try b.readPixels(S.hard_px[0..size]);
        const took = ticks() - start;
        w.swap();
        const t = try kit.canvas_soft.Target.init(S.soft_px[0..size], w.width, w.height);
        t.clear(kit.glass.Theme.canvas);
        const soft_start = ticks();
        try kit.canvas_soft.render(&l, &S.images, &S.text.atlas, t);
        const soft_took = ticks() - soft_start;
        const d = compare(S.hard_px[0..size], S.soft_px[0..size], w.width);
        std.debug.print("frame {d}: {d} commands, {d} quads in {d} draws, {d} us with reading back, software {d} us; largest difference {d}, {d} pixels beyond {d}\n", .{ frame, l.commands().len, b.quads, b.draws, took, soft_took, d.worst, d.strays, TOLERANCE });
        worst = @max(worst, d.worst);
        strays = @max(strays, d.strays);
        const g = try kit.canvas_soft.Target.init(S.hard_px[0..size], w.width, w.height);
        try save(frame, "gl", try g.png(&S.png));
        if (frame == 1) try save(frame, "soft", try t.png(&S.png));
    }
    if (strays > 0) return error.PicturesDiffer;
    try inSpace(w);
}

/// A scene through the shaders and in software. The edges are means of
/// points that the card chooses, so a few pixels may differ.
fn inSpace(w: anytype) !void {
    var l = S.list.list();
    try l.begin(w.width, w.height, w.scale);
    for (0..40) |i| {
        const k: f32 = @floatFromInt(i);
        for (0..256) |e| {
            const lit = (e * 7 + i * 13) % 31 == 0;
            try l.beam(.box(.{ k * 2.5 - 50, @as(f32, @floatFromInt(e / 16)) * 0.5 + 2, @as(f32, @floatFromInt(e % 16)) * 0.5 - 2 }, .{ if (lit) 1.2 else 0.1, 0.3, 0.3 }, if (lit) .{ 0.6, 0.4, 1 } else .{ 0.3, 0.4, 0.6 }));
            if (lit) l.beams[l.n_beams - 1].glow = 0.5;
        }
        try l.beam(.{ .a = .{ k * 2.5 - 50, 0, 0 }, .b = .{ k * 2.5 - 47.5, 0, 0 }, .high = 0.1, .deep = 0.1, .color = .{ 0.3, 0.7, 1 }, .glow = if (i % 5 == 0) 0.8 else 0 });
    }
    try l.scene(.{ .x = 20, .y = 20, .w = l.size().x - 40, .h = l.size().y - 60 }, 12, .{ .distance = 60, .yaw = -0.6, .pitch = 0.3 }, .{ 0.02, 0.025, 0.05, 1 }, 0.004);
    try l.end();
    var took: i64 = 0;
    for (0..20) |i| {
        const start = ticks();
        try S.gl.render(&l, &S.images, &S.text.atlas, kit.glass.Theme.canvas);
        if (mac) @import("gl").macos.find(*const fn () callconv(.c) void, "glFinish").?() else glFinish();
        if (i >= 10) took += ticks() - start;
    }
    const size = @as(usize, w.width) * w.height * 4;
    try S.gl.readPixels(S.hard_px[0..size]);
    const t = try kit.canvas_soft.Target.init(S.soft_px[0..size], w.width, w.height);
    t.clear(kit.glass.Theme.canvas);
    const start = ticks();
    try kit.canvas_soft.render(&l, &S.images, &S.text.atlas, t);
    const soft_took = ticks() - start;
    var apart: usize = 0;
    var sum: usize = 0;
    for (S.hard_px[0..size], S.soft_px[0..size], 0..) |p, q, i| {
        if (i % 4 == 3) continue;
        const d: usize = if (p > q) p - q else q - p;
        sum += d;
        if (d > 24) apart += 1;
    }
    std.debug.print("in space: {d} beams, own room: {}, {d} us a frame, software {d} us; {d} values far apart, mean {d:.3}\n", .{ l.n_beams, S.gl.room.many != 0, @divTrunc(took, 10), soft_took, apart, @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(size / 4 * 3)) });
    const g = try kit.canvas_soft.Target.init(S.hard_px[0..size], w.width, w.height);
    try save(9, "gl", try g.png(&S.png));
    try save(9, "soft", try t.png(&S.png));
    // (a Mac without a graphics card takes other points still)
    if (apart > size / @as(usize, if (mac) 100 else 400)) return error.PicturesDiffer;
}
extern "opengl32" fn glFinish() callconv(.c) void;

const Difference = struct { worst: u32, strays: usize };

fn compare(a: []const u8, b: []const u8, width: u32) Difference {
    var out = Difference{ .worst = 0, .strays = 0 };
    var i: usize = 0;
    while (i < a.len) : (i += 4) {
        var most: u32 = 0;
        // (a window's buffer need not have alpha)
        for (a[i..][0..3], b[i..][0..3]) |p, q| most = @max(most, if (p > q) p - q else q - p);
        out.worst = @max(out.worst, most);
        if (most > TOLERANCE) {
            out.strays += 1;
            if (out.strays <= 10) std.debug.print("  at {d},{d}: {any} and {any}\n", .{ (i / 4) % width, i / 4 / width, a[i..][0..3], b[i..][0..3] });
        }
    }
    return out;
}

fn ticks() i64 {
    if (mac) return @intCast(clock_gettime_nsec_np(8) / 1000);
    var t: w32.LARGE_INTEGER = .{};
    var f: w32.LARGE_INTEGER = .{};
    _ = w32.QueryPerformanceCounter(&t);
    _ = w32.QueryPerformanceFrequency(&f);
    return @divTrunc(t.QuadPart * 1_000_000, f.QuadPart);
}

extern "c" fn clock_gettime_nsec_np(clock: c_uint) u64;

/// The same with a file made through the C library.
fn saveMac(frame: usize, kind: []const u8, bytes: []const u8) !void {
    const prefix = std.mem.span(_NSGetArgv().*[1] orelse return);
    var name: [600]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&name, "{s}{d}-{s}.png", .{ prefix, frame, kind }, 0);
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
    if (fd < 0) return error.CannotWrite;
    defer _ = std.c.close(fd);
    var at: usize = 0;
    while (at < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + at, bytes.len - at);
        if (n <= 0) return error.CannotWrite;
        at += @intCast(n);
    }
}
extern "c" fn _NSGetArgv() *[*]const ?[*:0]const u8;

fn save(frame: usize, kind: []const u8, bytes: []const u8) !void {
    if (mac) return saveMac(frame, kind, bytes);
    // The prefix: what follows the program's name on the command line.
    const line = std.mem.span(w32.GetCommandLineW());
    var i: usize = 0;
    var quoted = false;
    while (i < line.len and (quoted or line[i] != ' ')) : (i += 1) {
        if (line[i] == '"') quoted = !quoted;
    }
    while (i < line.len and line[i] == ' ') i += 1;
    var name: [600]u16 = undefined;
    var tail: [64]u8 = undefined;
    const t = try std.fmt.bufPrint(&tail, "{d}-{s}.png", .{ frame, kind });
    const prefix = line[i..];
    if (prefix.len == 0) return;
    if (prefix.len + t.len >= name.len) return error.NameTooLong;
    @memcpy(name[0..prefix.len], prefix);
    for (t, 0..) |c, k| name[prefix.len + k] = c;
    name[prefix.len + t.len] = 0;
    const h = w32.CreateFileW(@ptrCast(&name), w32.GENERIC_WRITE, 0, null, w32.CREATE_ALWAYS, w32.FILE_ATTRIBUTE_NORMAL, null);
    if (h == w32.INVALID_HANDLE_VALUE) return error.CannotWrite;
    defer _ = w32.CloseHandle(h);
    var n: w32.DWORD = 0;
    if (w32.WriteFile(h, bytes.ptr, @intCast(bytes.len), &n, null) == 0 or n != bytes.len) return error.CannotWrite;
}
