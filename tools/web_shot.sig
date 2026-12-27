//! Shows a page in the web engine without a window and writes the picture:
//!
//!     web_shot PAGE.html OUT.png [WIDTH HEIGHT [MILLISECONDS]]
//!
//! What the page says on its console comes out as it is, a line each. Time
//! is made up: it stands still while the engine works. Nothing is fetched.
//! Used by web_compare.py.
const std = @import("std");
const web = @import("web");
const png = @import("png_encode");
const fonts = @import("web_client").files;

var page: web.Page = undefined;
var io: std.Io = undefined;
var clock: f64 = 1000;
var asked: [256]u32 = undefined;
var n_asked: usize = 0;

const Out = struct {
    fn console(_: ?*anyopaque, _: web.Level, w: []const u8) void {
        const f = std.Io.File.stdout();
        f.writeStreamingAll(io, w) catch {};
        f.writeStreamingAll(io, "\n") catch {};
    }
    fn title(_: ?*anyopaque, _: []const u8) void {}
    fn go(_: ?*anyopaque, _: []const u8, _: web.Go, _: []const u8) void {}
    fn fetch(_: ?*anyopaque, r: web.Request) void {
        if (n_asked == asked.len) return;
        asked[n_asked] = r.id;
        n_asked += 1;
    }
    fn cancel(_: ?*anyopaque, _: u32) void {}
    fn cursor(_: ?*anyopaque, _: web.Cursor) void {}
    fn dialog(_: ?*anyopaque, _: web.Dialog, _: []const u8, _: []const u8, _: []u8) ?[]const u8 {
        return null;
    }
    fn copy(_: ?*anyopaque, _: u32, _: []const u8) void {}
    fn keep(_: ?*anyopaque, _: []const u8, _: bool, _: []const u8) void {}
    fn cookie(_: ?*anyopaque, _: []const u8, _: []const u8) void {}
    fn print(_: ?*anyopaque) void {}
    fn download(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) void {}
    fn pick(_: ?*anyopaque, _: bool, _: []const u8) void {}
    fn wall(_: ?*anyopaque) f64 {
        return 1798286400000 + clock;
    }
    fn mono(_: ?*anyopaque) f64 {
        clock += 0.001;
        return clock;
    }
    fn random(_: ?*anyopaque) u64 {
        return 7;
    }
    fn offset(_: ?*anyopaque, _: f64) i32 {
        return 0;
    }
    fn stopping(_: ?*anyopaque) bool {
        return false;
    }
};
fn read(path: []const u8) ![]const u8 {
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const b = try std.heap.page_allocator.alloc(u8, @intCast(try f.length(io)));
    if (b.len > 0) _ = try f.readPositionalAll(io, b, 0);
    return b;
}
pub fn main(init: std.process.Init) !void {
    io = init.io;
    const a = std.heap.page_allocator;
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 3) return error.PageAndPictureNeeded;
    const w = if (argv.len > 4) try std.fmt.parseInt(u32, argv[3], 10) else 800;
    const h = if (argv.len > 4) try std.fmt.parseInt(u32, argv[4], 10) else 600;
    const ms = if (argv.len > 5) try std.fmt.parseFloat(f64, argv[5]) else 1000;
    const px = try a.alloc(u8, @as(usize, w) * h * 4);
    @memset(px, 255);
    const canvas = web.vector.Canvas.init(px, w, h, @as(usize, w) * 4);
    try page.init(.{ .w = @floatFromInt(w), .h = @floatFromInt(h), .still = true, .script_ms = 1e9 }, .{ .console = Out.console, .title = Out.title, .go = Out.go, .fetch = Out.fetch, .cancel = Out.cancel, .cursor = Out.cursor, .dialog = Out.dialog, .copy = Out.copy, .keep = Out.keep, .cookie = Out.cookie, .print = Out.print, .download = Out.download, .pick = Out.pick, .wall = Out.wall, .mono = Out.mono, .random = Out.random, .offset = Out.offset, .stopping = Out.stopping });
    for (fonts) |f| {
        var b: [200]u8 = undefined;
        const bytes = read(std.fmt.bufPrint(&b, "C:/Windows/Fonts/{s}", .{f.file}) catch continue) catch continue;
        page.addFont(.{ .family = f.family, .weight = f.weight, .italic = f.italic, .index = f.index, .bytes = bytes, .role = @enumFromInt(@intFromEnum(f.role)) });
    }
    try page.load(try read(argv[1]), "https://page.test/");
    const end = clock + ms;
    while (clock < end) {
        while (n_asked > 0) {
            n_asked -= 1;
            page.answer(.{ .id = asked[n_asked], .status = 0, .why = "nothing is fetched here" });
        }
        if (page.step()) continue;
        if (page.moving()) {
            _ = page.frame(canvas);
            clock += 16;
        } else clock += std.math.clamp(page.wait() orelse ms, 0.1, @max(0.1, end - clock));
    }
    _ = page.frame(canvas);
    for (0..@as(usize, w) * h) |i| px[i * 4 ..][0..4].* = .{ px[i * 4 + 2], px[i * 4 + 1], px[i * 4], 255 };
    const out = try a.alloc(u8, png.maxSize(w, h));
    const n = try png.encodeRGBA(px, w, h, out);
    const f = try std.Io.Dir.cwd().createFile(io, argv[2], .{});
    defer f.close(io);
    try f.writeStreamingAll(io, out[0..n]);
}
