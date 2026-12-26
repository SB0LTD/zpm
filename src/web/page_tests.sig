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
    var asked: u32 = 0;
    fn fetch(_: ?*anyopaque, r: page.Request) void {
        asked = r.id;
    }
    fn cancel(_: ?*anyopaque, _: u32) void {}
    fn cursor(_: ?*anyopaque, _: st.Cursor) void {}
    fn dialog(_: ?*anyopaque, _: page.Dialog, _: []const u8, _: []const u8, _: []u8) ?[]const u8 {
        return null;
    }
    var copied: u32 = 0;
    fn copy(_: ?*anyopaque, id: u32, _: []const u8) void {
        copied = id;
    }
    var kept: [200]u8 = undefined;
    var kept_n: usize = 0;
    fn keep(_: ?*anyopaque, site: []const u8, session: bool, stored: []const u8) void {
        if (session or !std.mem.eql(u8, site, "https://page.test") or stored.len > kept.len) return;
        @memcpy(kept[0..stored.len], stored);
        kept_n = stored.len;
    }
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
    const all = page.Outside{ .console = console, .title = title, .go = go, .fetch = fetch, .cancel = cancel, .cursor = cursor, .dialog = dialog, .copy = copy, .download = download, .pick = pick, .keep = keep, .wall = time, .mono = time, .random = random, .offset = offset, .stopping = stopping };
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
fn turn() void {
    const cv = v.Canvas.init(&px, 400, 300, 1600);
    for (0..30) |_| {
        while (one.step()) {}
        _ = one.frame(cv);
        Out.clock += 16;
    }
}
fn said(want: []const u8) !void {
    try std.testing.expectEqualStrings(want, Out.b[0..Out.n]);
    Out.n = 0;
}
test "what the app answers" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<script>const w=s=>navigator.clipboard.writeText(s).then(()=>console.log('taken'),e=>console.log(e.name));w('a');
        \\localStorage.setItem('k','v:1');localStorage.b='\u00e92';localStorage.gone=1;delete localStorage.gone</script><script src="/s.js"></script>
    , "https://page.test/");
    turn();
    one.copied(Out.copied, false);
    try said("= NotAllowedError\n");
    one.answer(.{ .id = Out.asked, .status = 0, .why = "not allowed" });
    turn();
    try said("= Failed to load the script https://page.test/s.js: not allowed\n");
    try std.testing.expectEqualStrings("1:3:kv:11:2:b\u{e9}2", Out.kept[0..Out.kept_n]);
    const next = "<script>console.log(localStorage.k,localStorage.length,localStorage.b,sessionStorage.length,localStorage.c);try{localStorage.setItem('x','y'.repeat(5e6))}catch(e){console.log(e.name)}localStorage.c=7</script>";
    one.restore(Out.kept[0..Out.kept_n], "");
    try one.load(next, "https://page.test/two");
    while (one.step()) {}
    try said("= v:1 2 \u{e9}2 0 undefined\n= QuotaExceededError\n");
    // What was not given away yet is there all the same; another site has nothing.
    try one.load(next, "https://page.test/three");
    while (one.step()) {}
    try said("= v:1 3 \u{e9}2 0 7\n= QuotaExceededError\n");
    try one.load(next, "https://other.test/");
    while (one.step()) {}
    try said("= undefined 0 undefined 0 undefined\n= QuotaExceededError\n");
}
test "files from outside" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<style>body{margin:0}</style><div id=a style="height:100px"></div><input type=file id=f style="display:block;height:50px;width:200px">
        \\<script>a.ondragover=e=>{e.preventDefault();console.log(e.dataTransfer.types.join(),e.dataTransfer.files.length)};
        \\a.ondragleave=()=>console.log('left');a.ondrop=e=>{e.preventDefault();const g=e.dataTransfer.files[0];g.text().then(t=>console.log(g.name,g.type,t))};
        \\f.onchange=()=>console.log('field',f.files[0].name)</script>
    , "https://page.test/");
    turn();
    const files = [_][3][]const u8{.{ "n.txt", "text/plain", "hi" }};
    try std.testing.expect(one.drag(.over, 10, 10, .{}, &.{}));
    try said("= Files 0\n");
    try std.testing.expect(!one.drag(.left, 0, 0, .{}, &.{}));
    try said("= left\n");
    try std.testing.expect(!one.drag(.over, 390, 290, .{}, &.{}));
    try std.testing.expect(one.drag(.drop, 10, 10, .{}, &files));
    turn();
    try said("= Files 0\n= n.txt text/plain hi\n");
    try std.testing.expect(one.drag(.over, 10, 110, .{}, &.{}));
    try std.testing.expect(one.drag(.drop, 10, 110, .{}, &files));
    turn();
    try said("= field n.txt\n");
}
test "codes, and an end to the words" {
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load("<p>\u{e9}\u{e9}\u{e9}\u{e9}</p><input autocomplete=one-time-code><input name=otp_code><input name=option><input type=password>", "https://page.test/");
    turn();
    const L = struct {
        var l: [4]things.Thing = undefined;
        var n: usize = 0;
        fn add(_: void, t: things.Thing) void {
            l[n] = t;
            n += 1;
        }
    };
    const s = try things.listTo(&one, {}, L.add, 5);
    try std.testing.expect(s.cut);
    try std.testing.expectEqualStrings("\u{e9}\u{e9}", s.words);
    try std.testing.expectEqual(@as(usize, 4), L.n);
    for (L.l, [4]bool{ true, true, false, false }, [4]bool{ true, true, false, true }) |t, code, secret| {
        try std.testing.expectEqual(code, t.is.code);
        try std.testing.expectEqual(secret, t.is.secret);
    }
    try std.testing.expectEqual(things.Why.secret, (try things.act(&one, L.l[1].n, .type, "123456", false)).why);
    try std.testing.expectEqual(things.Why.done, (try things.act(&one, L.l[1].n, .type, "123456", true)).why);
}
test {
    _ = woff;
    _ = @import("brotli.sig");
    _ = @import("space.sig");
    _ = @import("tone.sig");
}
