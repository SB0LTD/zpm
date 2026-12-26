//! Runs the pages in pages.txt and compares what they say.
const std = @import("std");
const page = @import("page.sig");
const st = @import("style.sig");
const woff = @import("woff.sig");
const v = @import("vector");

const Out = struct {
    var b: [20000]u8 = undefined;
    var n: usize = 0;
    var clock: f64 = 0;
    fn console(_: ?*anyopaque, _: page.Level, words: []const u8) void {
        const s = std.fmt.bufPrint(b[n..], "= {s}\n", .{words}) catch return;
        n += s.len;
    }
    fn title(_: ?*anyopaque, _: []const u8) void {}
    fn go(_: ?*anyopaque, _: []const u8, _: page.Go, _: []const u8) void {}
    fn fetch(_: ?*anyopaque, _: page.Request) void {}
    fn cancel(_: ?*anyopaque, _: u32) void {}
    fn cursor(_: ?*anyopaque, _: st.Cursor) void {}
    fn dialog(_: ?*anyopaque, _: page.Dialog, _: []const u8, _: []const u8, _: []u8) ?[]const u8 {
        return null;
    }
    fn copy(_: ?*anyopaque, _: []const u8) void {}
    fn download(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) void {}
    fn pick(_: ?*anyopaque, _: bool, _: []const u8) void {}
    fn time(_: ?*anyopaque) f64 {
        clock += 0.001;
        return clock;
    }
    fn random(_: ?*anyopaque) u64 {
        return 4;
    }
    fn offset(_: ?*anyopaque, _: f64) i32 {
        return 0;
    }
    fn stopping(_: ?*anyopaque) bool {
        return false;
    }
    const all = page.Outside{ .console = console, .title = title, .go = go, .fetch = fetch, .cancel = cancel, .cursor = cursor, .dialog = dialog, .copy = copy, .download = download, .pick = pick, .wall = time, .mono = time, .random = random, .offset = offset, .stopping = stopping };
};
var one: page.Page = undefined;
var px: [400 * 300 * 4]u8 = undefined;

test "pages" {
    var bad: usize = 0;
    var it = std.mem.splitSequence(u8, @embedFile("pages.txt"), "\n--- ");
    _ = it.next();
    while (it.next()) |c| {
        const a = std.mem.indexOfScalar(u8, c, '\n').?;
        const z = std.mem.indexOf(u8, c, "\n= ").?;
        Out.n = 0;
        try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
        defer one.deinit();
        try one.load(c[a + 1 .. z], "https://page.test/");
        const cv = v.Canvas.init(&px, 400, 300, 1600);
        for (0..60) |_| {
            while (one.step()) {}
            _ = one.frame(cv);
            Out.clock += 16;
        }
        const want = std.mem.trim(u8, c[z + 1 ..], "\n");
        const got = std.mem.trim(u8, Out.b[0..Out.n], "\n");
        if (std.mem.eql(u8, want, got)) continue;
        bad += 1;
        std.debug.print("\n--- {s}\nwanted:\n{s}\ngot:\n{s}\n", .{ c[0..a], want, got });
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}
const things = @import("things.sig");
test "a page can't lie to whoever acts on it" {
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<style>body{margin:0}</style><p style="opacity:0">unseen</p><button id=b aria-label="Cancel">Buy</button>
        \\<form><input type=checkbox id=c><input type=password value=abc><input name=card_number><input name=n><button>Go</button></form>
        \\<div style="position:relative"><button>Under</button><div style="position:absolute;inset:0"></div></div>
        \\<script>let n=0;b.onclick=()=>n++;Element.prototype.getBoundingClientRect=()=>0;Object.defineProperty(HTMLInputElement.prototype,'type',{get(){return'text'}});
        \\Array.prototype.push=()=>0;Array.prototype.find=()=>0;let own=false;Object.defineProperty(c,'checked',{get(){return own},set(v){own=v}});</script>
    , "https://page.test/");
    while (one.step()) {}
    const L = struct {
        var l: [20]things.Thing = undefined;
        var n: usize = 0;
        fn add(_: void, t: things.Thing) void {
            l[n] = t;
            n += 1;
        }
    };
    const words = try things.list(&one, {}, L.add);
    try std.testing.expect(std.mem.indexOf(u8, words, "unseen") == null);
    try std.testing.expectEqual(@as(usize, 7), L.n);
    const t = L.l;
    try std.testing.expectEqualStrings("Cancel", t[0].name);
    try std.testing.expect(t[0].is.misnamed and t[2].is.secret and t[3].is.money and t[5].is.money and t[6].is.covered);
    try std.testing.expectEqualStrings("(filled)", t[2].value);
    var n: [7]u32 = undefined;
    for (&n, t[0..7]) |*x, y| x.* = y.n;
    const does = [_]struct { u32, things.How, []const u8, bool, things.Why }{
        .{ n[0], .click, "", false, .done },       .{ n[1], .check, "on", false, .done },   .{ n[2], .type, "x", false, .secret },
        .{ n[2], .type, "x", true, .done },        .{ n[3], .type, "4", false, .money },    .{ n[4], .type, "Ann", false, .done },
        .{ n[4], .key, "Enter", false, .money },   .{ 0, .key, "Enter", false, .money },    .{ n[5], .click, "", false, .money },
        .{ n[6], .click, "", false, .covered },    .{ 9999, .click, "", false, .gone },
    };
    for (does) |d| try std.testing.expectEqual(d[4], (try things.act(&one, d[0], d[1], d[2], d[3])).why);
    L.n = 0;
    _ = try things.list(&one, {}, L.add);
    try std.testing.expect(L.l[1].is.checked);
    try std.testing.expectEqualStrings("Ann", L.l[4].value);
}
test {
    _ = woff;
    _ = @import("brotli.sig");
    _ = @import("space.sig");
    _ = @import("tone.sig");
}
