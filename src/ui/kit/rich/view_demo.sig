//! Draws a Markdown file as a chat message into a PNG, in software: to look
//! at `view` without a window. No part of the kit.
//!
//!   view_demo in.md out.png [width=720] [scale=1] [light] [lines=20] [wrap]
//!             [streaming] [select=a-b] [find=word] [scroll=x] [at=x,y]
//!             [top=y] [height=h] [bundled] [open] [list]
//!
//! `bundled` leaves the system's fonts out, `open` unfolds long code, `list`
//! prints the elements.

const std = @import("std");
const kit = @import("ui_kit");
const rich = kit.rich;
const canvas = kit.canvas;

const MARGIN = 24;
const BIG = 1 << 19;
const MAX_PIXELS = 24 << 20;

const S = struct {
    var source: [BIG]u8 = undefined;
    var parse: rich.markdown.Buffers(.forBytes(BIG)) = undefined;
    var lay: rich.document.Buffers(.{ .items = 1 << 18, .leaves = 1 << 16, .regions = 1 << 13, .lines = 1 << 17 }) = undefined;
    var sys: kit.text.System = undefined;
    var list: canvas.Storage(.{ .cmds = 1 << 17, .glyphs = 1 << 19, .points = 1 << 18, .clips = 1 << 14 }) = .{};
    var images: canvas.Images = .{};
    var out: rich.view.OutputBuffers(4096, 1 << 18) = undefined;
    var matches: [5000]rich.document.Match = undefined;
    var pixels: [MAX_PIXELS * 4]u8 = undefined;
    var png: [MAX_PIXELS * 4 + (1 << 20)]u8 = undefined;
    var photo: [240 * 150 * 4]u8 = undefined;
    var photo_id: canvas.ImageId = .none;
    var doc: rich.markdown.Doc = undefined;
};

fn picture(_: *anyopaque, link: u32) rich.view.Picture {
    var buf: [256]u8 = undefined;
    const url = S.doc.url(link, &buf) orelse return .loading;
    if (std.mem.find(u8, url, "missing") != null) return .{ .failed = "Not found" };
    if (std.mem.find(u8, url, "later") != null) return .loading;
    return .{ .ready = .{ .id = S.photo_id, .w = 240, .h = 150 } };
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    const in = args.next() orelse return error.MissingArgument;
    const to = args.next() orelse return error.MissingArgument;
    var width: f32 = 720;
    var scale: f32 = 1;
    var options: rich.document.Options = .{ .width = 0, .max_code_lines = 20 };
    var o: rich.view.Options = .{ .x = MARGIN, .y = MARGIN };
    var streaming = false;
    var scroll: f32 = 0;
    var top: f32 = 0;
    var most: f32 = 1e9;
    var word: []const u8 = "";
    var print = false;
    var unfold = false;
    try S.sys.init();
    while (args.next()) |a| {
        const eq = std.mem.findScalar(u8, a, '=') orelse a.len;
        const key = a[0..eq];
        const value = a[@min(eq + 1, a.len)..];
        if (std.mem.eql(u8, key, "width")) width = try number(value);
        if (std.mem.eql(u8, key, "scale")) scale = try number(value);
        if (std.mem.eql(u8, key, "light")) o.look = &rich.view.Look.light;
        if (std.mem.eql(u8, key, "lines")) options.max_code_lines = @intFromFloat(try number(value));
        if (std.mem.eql(u8, key, "wrap")) options.wrap_code = true;
        if (std.mem.eql(u8, key, "streaming")) streaming = true;
        if (std.mem.eql(u8, key, "scroll")) scroll = try number(value);
        if (std.mem.eql(u8, key, "top")) top = try number(value);
        if (std.mem.eql(u8, key, "height")) most = try number(value);
        if (std.mem.eql(u8, key, "find")) word = value;
        if (std.mem.eql(u8, key, "bundled")) S.sys.useSystemFonts(false);
        if (std.mem.eql(u8, key, "list")) print = true;
        if (std.mem.eql(u8, key, "open")) unfold = true;
        if (std.mem.eql(u8, key, "select")) {
            const dash = std.mem.findScalar(u8, value, '-') orelse return error.BadArgument;
            o.selection = .{ @intFromFloat(try number(value[0..dash])), @intFromFloat(try number(value[dash + 1 ..])) };
        }
        if (std.mem.eql(u8, key, "at")) {
            const comma = std.mem.findScalar(u8, value, ',') orelse return error.BadArgument;
            o.pointer = .{ .x = try number(value[0..comma]), .y = try number(value[comma + 1 ..]) };
        }
    }
    for (0..150) |y| for (0..240) |x| {
        const p = S.photo[(y * 240 + x) * 4 ..][0..4];
        const hill = 95 + 22 * @sin(@as(f32, @floatFromInt(x)) / 26);
        p.* = if (@as(f32, @floatFromInt(y)) > hill) .{ 40, @intCast(90 + x / 4), 90, 255 } else .{ @intCast(120 + y), @intCast(90 + y / 2), 220, 255 };
    };
    S.photo_id = try S.images.add(&S.photo, 240, 150, false);

    const source = try std.Io.Dir.cwd().readFile(init.io, in, &S.source);
    var parser = rich.markdown.Parser.init(S.parse.storage());
    try parser.update(source, !streaming);
    S.doc = parser.doc();
    var lay = rich.document.Layout.init(S.lay.storage());
    var fonts = rich.view.Fonts.init(&S.sys);
    fonts.pictures = .{ .ctx = &S.images, .get = picture };
    options.width = width - 2 * MARGIN;
    var unfolded: [64]rich.document.Override = undefined;
    if (unfold) {
        var n: usize = 0;
        for (S.doc.blocks, 0..) |b, i| if (b.kind == .code and n < unfolded.len) {
            unfolded[n] = .{ .block = @intCast(i), .expanded = true };
            n += 1;
        };
        options.overrides = unfolded[0..n];
    }
    try lay.update(S.doc, fonts.measure(), options);
    for (lay.regions()) |*r| {
        if (scroll > 0) r.scroll_x = @min(scroll, r.maxScroll());
    }
    if (word.len > 0) {
        o.matches = S.matches[0..rich.document.find(S.doc, word, &S.matches).count];
        o.current = 0;
    }
    if (streaming) o.cursor = 1;
    o.y -= top;

    const height = @min(most, lay.height - top + 2 * MARGIN);
    const w: u32 = @intFromFloat(@round(width * scale));
    const h: u32 = @intFromFloat(@min(@round(height * scale), @as(f32, @floatFromInt(MAX_PIXELS / w))));
    S.sys.beginFrame();
    var l = S.list.list();
    try l.begin(w, h, scale);
    try l.rect(.{ .x = 0, .y = 0, .w = width, .h = height }, o.look.surface);
    var out = S.out.output();
    try rich.view.draw(&l, &fonts, &lay, o, &out);
    try l.end();
    const target = try kit.canvas_soft.Target.init(S.pixels[0 .. @as(usize, w) * h * 4], w, h);
    target.clear(o.look.surface);
    try kit.canvas_soft.render(&l, &S.images, &S.sys.atlas, target);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = to, .data = try target.png(&S.png) });
    std.debug.print("{s}: {d}x{d}, {d} commands, {d} glyphs, {d} elements, {d} missing, {d} failures\n", .{ to, w, h, l.n_cmds, l.n_glyphs, out.n, S.sys.missing, fonts.failures });
    if (print) for (out.list()) |e| std.debug.print("{x:0>16} {t} {t} \"{s}\" {s} [{d:.0} {d:.0} {d:.0} {d:.0}] part {d}{s}\n", .{ e.id, e.role, e.action, e.label, e.value, e.rect.x, e.rect.y, e.rect.w, e.rect.h, e.part, if (e.enabled) "" else " off" });
}

fn number(s: []const u8) !f32 {
    return std.fmt.parseFloat(f32, s);
}
