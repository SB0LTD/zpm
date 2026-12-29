//! Runs the pages in pages.txt and compares what they say.
const std = @import("std");
const page = @import("page.sig");
const st = @import("style.sig");
const woff = @import("woff.sig");
const pdf = @import("pdf.sig");
const web_text = @import("text.sig");
const v = @import("vector");
const js = @import("js");

const Out = struct {
    var b: [20000]u8 = undefined;
    var n: usize = 0;
    var clock: f64 = 0;
    fn console(_: ?*anyopaque, _: page.Level, words: []const u8) void {
        const s = std.fmt.bufPrint(b[n..], "= {s}\n", .{words}) catch return;
        n += s.len;
    }
    fn title(_: ?*anyopaque, _: []const u8) void {}
    fn go(_: ?*anyopaque, to: []const u8, how: page.Go, _: []const u8) void {
        if (how != .new) return;
        const s = std.fmt.bufPrint(b[n..], "go {s} {s}\n", .{ @tagName(how), to }) catch return;
        n += s.len;
    }
    fn cookie(_: ?*anyopaque, site: []const u8, words: []const u8) void {
        const s = std.fmt.bufPrint(b[n..], "cookie {s} {s}\n", .{ site, words }) catch return;
        n += s.len;
    }
    fn print(_: ?*anyopaque) void {
        const s = std.fmt.bufPrint(b[n..], "print\n", .{}) catch return;
        n += s.len;
    }
    var asked: u32 = 0;
    var asked_head: [200]u8 = undefined;
    var asked_head_n: usize = 0;
    var socket_id: u32 = 0;
    fn socket(_: ?*anyopaque, c: page.SocketCall) void {
        const s = switch (c) {
            .open => |x| std.fmt.bufPrint(b[n..], "socket {s} {s}\n", .{ x.url, x.protocols }),
            .send => |x| std.fmt.bufPrint(b[n..], "send {} {d}\n", .{ x.text, x.bytes.len }),
            .close => |x| std.fmt.bufPrint(b[n..], "close {d} {s}\n", .{ x.code, x.reason }),
        } catch return;
        n += s.len;
        if (c == .open) socket_id = c.open.id;
    }
    fn frame(_: ?*anyopaque, c: page.FrameCall) void {
        const s = switch (c) {
            .fetch => |x| std.fmt.bufPrint(b[n..], "{s} {s} {s}\n", .{ @tagName(x.r.what), x.from, x.r.url }),
            .socket => |x| std.fmt.bufPrint(b[n..], "socket {s} {s}\n", .{ x.from, x.url }),
        } catch return;
        n += s.len;
        if (c == .fetch) asked = c.fetch.r.id;
    }
    var asked_url: [200]u8 = undefined;
    var asked_n: usize = 0;
    fn fetch(_: ?*anyopaque, r: page.Request) void {
        asked = r.id;
        asked_n = @min(r.url.len, asked_url.len);
        @memcpy(asked_url[0..asked_n], r.url[0..asked_n]);
        asked_head_n = @min(r.headers.len, asked_head.len);
        @memcpy(asked_head[0..asked_head_n], r.headers[0..asked_head_n]);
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
    var asked_media: u32 = 0;
    fn media(_: ?*anyopaque, c: page.MediaCall) void {
        const s = switch (c) {
            .ask => |x| std.fmt.bufPrint(b[n..], "ask {} {} {d}\n", .{ x.mic, x.camera, x.w }),
            inline .drop, .stop => |x, k| std.fmt.bufPrint(b[n..], "{s} {d}\n", .{ @tagName(k), x }),
            else => std.fmt.bufPrint(b[n..], "{s}\n", .{@tagName(c)}),
        } catch return;
        n += s.len;
        switch (c) {
            .ask => |x| asked_media = x.id,
            .list => |x| asked_media = x,
            else => {},
        }
    }
    const all = page.Outside{ .console = console, .title = title, .go = go, .fetch = fetch, .cancel = cancel, .cursor = cursor, .dialog = dialog, .copy = copy, .download = download, .pick = pick, .keep = keep, .cookie = cookie, .print = print, .wall = time, .mono = time, .random = random, .offset = offset, .stopping = stopping };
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
test "sheets write addresses from where they are; far pictures wait" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<!DOCTYPE html><link rel=stylesheet href="/deep/one.css"><body><p id=a></p><div style="height:9000px"></div><img id=i loading=lazy src="/far.png" sizes="(min-width: 768px) 50vw, 100vw" srcset="/s.png 100w,/m.png 400w,/l.png 1600w" alt=x width=10 height=10>
        \\<script>i.onload=()=>console.log('came',i.complete);i.onerror=()=>console.log('failed',i.complete)</script>
    , "https://page.test/");
    turn();
    try std.testing.expectEqualStrings("https://page.test/deep/one.css", Out.asked_url[0..Out.asked_n]);
    one.answer(.{ .id = Out.asked, .body = "\xEF\xBB\xBF@import url( more/two.css );@import 'data:text/css,p%7Bheight:5px%7D';/* url(no) */p{background:url(\"../pic.png\"),url(#x)}" });
    turn();
    try std.testing.expectEqualStrings("https://page.test/deep/more/two.css", Out.asked_url[0..Out.asked_n]);
    one.answer(.{ .id = Out.asked, .body = "p{width:7px}" });
    turn();
    try std.testing.expectEqualStrings("https://page.test/pic.png", Out.asked_url[0..Out.asked_n]);
    one.evaluate("console.log(a.offsetWidth,a.offsetHeight,i.complete);scrollTo(0,8500)");
    turn();
    try said("= 7 5 false\n");
    try std.testing.expectEqualStrings("https://page.test/m.png", Out.asked_url[0..Out.asked_n]);
    one.answer(.{ .id = Out.asked, .status = 404 });
    turn();
    try said("= Failed to load the picture https://page.test/m.png: 404\n= failed true\n");
}
test "pictures in the window come first, and a lost one is asked for again" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<body><div style="height:2000px"></div><script>for(let i=1;i<10;i++)document.body.append(Object.assign(new Image(9,9),{src:`/${i}.svg`}))</script>
        \\<img id=x src="/x.svg" width=9 height=9 style="position:fixed;left:0;top:0" onload="console.log('came',complete)" onerror="console.log('lost');src='/x.svg'">
    , "https://page.test/");
    turn();
    try std.testing.expectEqualStrings("https://page.test/8.svg", Out.asked_url[0..Out.asked_n]);
    const svg = "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='4'><rect width='8' height='4'/></svg>";
    one.answer(.{ .id = Out.asked, .body = svg });
    try std.testing.expectEqualStrings("https://page.test/x.svg", Out.asked_url[0..Out.asked_n]);
    const first = Out.asked;
    one.answer(.{ .id = first, .status = 0, .why = "too much" });
    try std.testing.expect(Out.asked != first);
    try std.testing.expectEqualStrings("https://page.test/x.svg", Out.asked_url[0..Out.asked_n]);
    one.answer(.{ .id = Out.asked, .body = svg });
    try said("= Failed to load the picture https://page.test/x.svg: too much\n= lost\n= came true\n");
    try std.testing.expectEqualStrings("https://page.test/9.svg", Out.asked_url[0..Out.asked_n]);
}
test "sockets, streams of events, and answers in parts" {
    Out.n = 0;
    var o = Out.all;
    o.socket = Out.socket;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, o);
    defer one.deinit();
    try one.load(
        \\<script>const s=new WebSocket('/live',['a','b']);s.binaryType='arraybuffer';
        \\s.onopen=()=>{console.log('open',s.protocol);s.send('hi\u00e9');s.send(new Uint8Array([1,2]));console.log(s.bufferedAmount)};
        \\s.onmessage=e=>{console.log(typeof e.data=='string'?e.data:e.data.byteLength,e.origin,s.bufferedAmount);if(e.data=='x')s.close(3001,'by')};
        \\s.onclose=e=>console.log(e.code,e.reason,e.wasClean,s.readyState);
        \\for(const f of [()=>new WebSocket('ftp://x'),()=>new WebSocket('/x',['a','a']),()=>s.send('')])try{f()}catch(e){console.log(e.name)}</script>
    , "https://page.test/");
    turn();
    try said("socket wss://page.test/live a, b\n= SyntaxError\n= SyntaxError\n= InvalidStateError\n");
    const id = Out.socket_id;
    one.socketNews(id, .{ .opened = .{ .protocol = "a", .extensions = "" } });
    try said("= open a\nsend true 4\nsend false 2\n= 6\n");
    one.socketNews(id, .{ .sent = 4 });
    one.socketNews(id, .{ .message = .{ .text = false, .bytes = "\x00\xff\x01" } });
    one.socketNews(id, .{ .message = .{ .text = true, .bytes = "x" } });
    one.socketNews(id, .{ .message = .{ .text = true, .bytes = "too late" } });
    try said("= 3 wss://page.test 2\n= x wss://page.test 2\nclose 3001 by\n");
    one.socketNews(id, .{ .closed = .{ .code = 3001, .reason = "by", .clean = true, .why = "" } });
    one.socketNews(id, .{ .closed = .{ .code = 1, .reason = "", .clean = true, .why = "" } });
    try said("= 3001 by true 3\n");

    one.evaluate("fetch('/s').then(async r=>{const c=r.clone();console.log(r.status,r.headers.get('x'));for await(const b of r.body)console.log(new TextDecoder().decode(b));console.log(await c.text(),r.bodyUsed)})");
    one.answerPart(Out.asked, .{ .begin = .{ .status = 200, .headers = "X: y\r\n", .why = "" } });
    one.answerPart(Out.asked, .{ .bytes = "ab" });
    try said("= 200 y\n= ab\n");
    one.answerPart(Out.asked, .{ .bytes = "cd" });
    one.answerPart(Out.asked, .{ .end = "" });
    try said("= cd\n= abcd true\n");

    one.evaluate("const q=new EventSource('/e');q.onmessage=e=>console.log(e.data,e.lastEventId);q.addEventListener('up',e=>console.log('up',e.data));q.onerror=()=>console.log('again',q.readyState)");
    const first = Out.asked;
    one.answerPart(first, .{ .begin = .{ .status = 200, .headers = "Content-Type: text/event-stream; charset=utf-8\r\n", .why = "" } });
    one.answerPart(first, .{ .bytes = ": x\r\nid: 7\r\ndata: a\r" });
    one.answerPart(first, .{ .bytes = "\ndata: b\r\n\r\nevent: up\ndata:c\n\nretry: 10\nda" });
    one.answerPart(first, .{ .end = "" });
    try said("= a\nb 7\n= up c\n= again 0\n");
    turn();
    try std.testing.expect(Out.asked != first);
    try std.testing.expect(std.mem.indexOf(u8, Out.asked_head[0..Out.asked_head_n], "last-event-id: 7\r\n") != null);
    one.answer(.{ .id = Out.asked, .status = 204 });
    turn();
    try said("= EventSource https://page.test/e: the server answered with 204\n= again 2\n");
}
test "a video shows its poster until it plays" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load("<body style='margin:0'><video id=v preload=none poster='//page.test/p.svg'></video>", "https://page.test/");
    turn();
    try std.testing.expectEqualStrings("https://page.test/p.svg", Out.asked_url[0..Out.asked_n]);
    one.answer(.{ .id = Out.asked, .body = "<svg xmlns='http://www.w3.org/2000/svg' width='80' height='40'><rect width='80' height='40' fill='#00f'/></svg>" });
    turn();
    one.evaluate("console.log(v.clientWidth,v.clientHeight)");
    try said("= 80 40\n");
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[(20 * 400 + 40) * 4 ..][0..4]);
}
test "a page inside of the page: whose requests, its input, and who may not be there" {
    Out.n = 0;
    var o = Out.all;
    o.frame = Out.frame;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, o);
    defer one.deinit();
    try one.load("<iframe id=f src=/in style='position:absolute;left:50px;top:20px;width:200px;height:100px;border:0'></iframe>", "https://page.test/");
    turn();
    try said("frame https://page.test/ https://page.test/in\n");
    one.answer(.{ .id = Out.asked, .url = "https://other.test/x", .body = 
        \\<body style="margin:0"><button style="display:block;width:100px;height:50px" onclick="console.log('click',event.clientX,event.clientY)">b</button>
        \\<input style="position:absolute;left:0;top:60px;width:100px;height:20px" oninput="console.log(this.value)">
        \\<script>fetch('/d').then(r=>r.text()).then(t=>console.log(t,location.href,document.cookie===''))</script>
    });
    turn();
    try said("fetch https://other.test/x https://other.test/d\n");
    one.answer(.{ .id = Out.asked, .body = "D" });
    turn();
    try said("= D https://other.test/x true\n");
    one.mouseMove(60, 30, .{});
    one.mouseDown(60, 30, 0, 1, .{});
    one.mouseUp(60, 30, 0, 1, .{});
    one.mouseDown(60, 90, 0, 1, .{});
    one.mouseUp(60, 90, 0, 1, .{});
    one.typeText("hi");
    one.evaluate("console.log(document.activeElement.id)");
    try said("= click 10 10\n= hi\n= f\n");
    one.evaluate("f.src='/no'");
    turn();
    try said("frame https://page.test/ https://page.test/no\n");
    one.answer(.{ .id = Out.asked, .headers = "X-Frame-Options: DENY\r\n", .body = "x" });
    turn();
    try said("= The page inside of this page cannot be shown: its site does not allow to show it inside of this page. https://page.test/no\n");
}
test "TypeScript in files" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load("<script type=module src=/a.ts></script>", "https://page.test/");
    turn();
    one.answer(.{ .id = Out.asked, .body = "import { f, type T } from './b';\nimport { U } from './types';\nconst t: T & U = f<number>(2);\nconsole.log(t);" });
    turn();
    one.answer(.{ .id = Out.asked, .status = 404 });
    turn();
    one.answer(.{ .id = Out.asked, .body = "export type T = number;\nexport const f = <A>(a: A) => a;" });
    turn();
    try said("= 2\n");
}
test "libraries that left an object are modules, whole and in parts" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<script>window._=Object.assign(function(){},{debounce:()=>'late',chunk:()=>'cut'});window.Chart=class{static helpers={color:()=>'red'}};window.d3={scaleLinear:()=>'scale'};
        \\window.Recharts=Object.defineProperty({Line:'line',default:'own'},'__esModule',{value:true})</script>
        \\<script type=module>import _,{chunk} from 'lodash';import late from 'lodash/debounce';import {debounce} from 'lodash/debounce.js';import {color} from 'chart.js/helpers';
        \\import {scaleLinear} from 'd3-scale';import own,{Line} from 'recharts';import * as all from 'd3';
        \\console.log(chunk(),_.chunk===chunk,late(),late===debounce,color(),scaleLinear(),own,Line,Object.keys(all).join());
        \\import('lodash/nothing').catch(e=>console.log(e.message));import('date-fns').catch(e=>console.log(e.message));
        \\(async()=>console.log(Object.keys(await import('data:text/javascript,1')).length,Object.keys(await import(URL.createObjectURL(new Blob(['export const b=1,a=2,B=3;export default 4'])))).join()))().catch(e=>console.log(e))</script>
    , "https://page.test/");
    turn();
    try said("= cut true late true red scale own line default,scaleLinear\n= Failed to resolve module specifier 'lodash/nothing'\n= Failed to resolve module specifier 'date-fns'\n= 0 B,a,b,default\n");
}
const search = @import("search.sig");
test "words are found across elements and lines, and only what is shown" {
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load("<p>Fi<b>nd</b> me</p><p style='visibility:hidden'>find me</p><p style='display:none'>find me</p><div style='height:2000px'></div><p>FIND&nbsp;me \u{c9}t\u{e9}</p><input value='find me'>", "https://page.test/");
    turn();
    const F = search.Found;
    try std.testing.expectEqual(F{ .at = 1, .count = 3 }, search.find(&one, "find me", .first));
    try std.testing.expectEqual(@as(f32, 0), one.scroll[1]);
    try std.testing.expectEqual(F{ .at = 2, .count = 3 }, search.find(&one, "find me", .next));
    try std.testing.expect(one.scroll[1] > 1000);
    turn();
    try std.testing.expectEqual(F{ .at = 1, .count = 3 }, search.find(&one, "find me", .back));
    try std.testing.expectEqual(F{ .at = 3, .count = 3 }, search.find(&one, "find me", .back));
    try std.testing.expectEqual(F{ .at = 1, .count = 1 }, search.find(&one, "\u{e9}T\u{c9}", .first));
    try std.testing.expectEqual(F{}, search.find(&one, "not there", .first));
    try std.testing.expectEqual(F{}, search.find(&one, "", .first));
}
test "a link under the middle button, cookies, print()" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    one.bringCookies("a=1; b=x=y");
    try one.load(
        \\<style>body{margin:0}a{display:block;height:20px}</style><a href="/two"></a><a href="/no" onauxclick="event.preventDefault()"></a>
        \\<script>console.log(document.cookie);document.cookie='c=3; path=/';document.cookie='a=; max-age=0';document.cookie='h=1; HttpOnly';console.log(document.cookie);print()</script>
    , "https://page.test/");
    turn();
    try said("= a=1; b=x=y\ncookie https://page.test c=3; path=/\ncookie https://page.test a=; max-age=0\n= b=x=y; c=3\nprint\n");
    for ([_]f32{ 10, 30 }) |y| {
        one.mouseDown(5, y, 1, 1, .{});
        one.mouseUp(5, y, 1, 1, .{});
    }
    try said("go new https://page.test/two\n");
    one.newCookies("z=9");
    one.evaluate("console.log(document.cookie)");
    try said("= z=9\n");
}
test "larger letters, and the page on paper" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<style>body{margin:0}#a{font-size:10px;width:50px}#b{font-size:2em}#c{height:150px}#d{height:100px;break-inside:avoid}@media print{#c{height:120px}}</style>
        \\<div id=a><div id=b></div></div><div id=c></div><div id=d></div>
        \\<script>const say=()=>{const s=n=>getComputedStyle(n).fontSize;console.log(s(a),s(b),s(document.body),a.offsetWidth,c.offsetHeight)};onbeforeprint=()=>console.log('before');onafterprint=()=>console.log('after');say()</script>
    , "https://page.test/");
    turn();
    one.letters(1.5);
    one.evaluate("say()");
    try said("= 10px 20px 16px 50 150\n= 15px 30px 24px 50 150\n");
    var a = js.heap.Arena{ .region = try js.heap.Region.reserve(256 << 20) };
    defer a.region.release();
    // 180 high: 120 and 100, which is not cut
    const b = one.print(.{ .w = 200, .h = 200, .margin = 10, .dpr = 1 }, &a) orelse return error.NoPdf;
    try std.testing.expect(std.mem.indexOf(u8, b, "/Count 2 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, b, "/Width 180 /Height 120 ") != null and std.mem.indexOf(u8, b, "/Width 180 /Height 100 ") != null);
    one.evaluate("say()");
    try said("= before\n= after\n= 15px 30px 24px 50 150\n");
}
test "words of the paper are text in their own font" {
    const S = struct {
        fn be(comptime list: []const u16) [list.len * 2]u8 {
            var b: [list.len * 2]u8 = undefined;
            for (list, 0..) |x, i| std.mem.writeInt(u16, b[2 * i ..][0..2], x, .big);
            return b;
        }
    };
    // A is a square, B is made of A, C is not used
    const square = [_]u16{ 1, 100, 0, 800, 700, 3, 0, 0x0101, 0x0101, 100, 700, 0, 0xFD44, 0, 0, 700, 0 };
    var a = js.heap.Arena{ .region = try js.heap.Region.reserve(256 << 20) };
    defer a.region.release();
    const font = try pdf.sfnt(&a, &.{
        .{ "cmap", &S.be(&.{ 0, 1, 3, 1, 0, 12, 4, 32, 0, 4, 4, 1, 0, 67, 0xFFFF, 0, 65, 0xFFFF, 0xFFC0, 1, 0, 0 }) },
        .{ "glyf", &S.be(&(square ++ [_]u16{ 0xFFFF, 100, 0, 800, 700, 2, 1, 0 } ++ square)) },
        .{ "head", &S.be(&.{ 1, 0, 0, 0, 0, 0, 0x5F0F, 0x3CF5, 0, 1000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 800, 800, 0, 8, 2, 0, 0 }) },
        .{ "hhea", &S.be(&.{ 1, 0, 800, 0xFF38, 0, 1000, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 4 }) },
        .{ "hmtx", &S.be(&.{ 500, 0, 1000, 0, 1000, 0, 1000, 0 }) },
        .{ "loca", &S.be(&.{ 0, 0, 17, 25, 42 }) },
        .{ "maxp", &S.be(&.{ 1, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }) },
    });
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    one.addFont(.{ .family = "t", .bytes = font });
    // The second line lies under something.
    try one.load("<style>body{margin:0;font:20px/30px t}i{position:absolute;top:30px;left:0;width:100px;height:30px;background:lime}</style><div>AB A</div><div>BBA</div><i></i>", "https://page.test/");
    turn();
    const b = one.print(.{ .w = 200, .h = 200, .margin = 10, .dpr = 1 }, &a) orelse return error.NoPdf;
    // (a blank is half as wide as a letter)
    for ([_][]const u8{ "/F0 20.000 Tf 0 Tr", "[<00010002>-500<0001>] TJ", " 3 Tr", "[<000200020001>] TJ", "2 beginbfchar\n<0001> <0041>\n<0002> <0042>\n", "/W [1 [1000] 2 [1000] ]" }) |x| {
        if (std.mem.indexOf(u8, b, x) == null) {
            std.debug.print("not in the PDF: {s}\n", .{x});
            return error.NotThere;
        }
    }
    const inflate = @import("inflate");
    const z = &(try a.alloc(inflate.Inflate, 1))[0];
    const L = struct {
        /// What is packed behind `key`.
        fn bytes(all: []const u8, key: []const u8, how: *inflate.Inflate, to: []u8) ![]const u8 {
            const at = std.mem.indexOf(u8, all, key) orelse return error.NotThere;
            const n = std.mem.indexOfPos(u8, all, at, "/Length ").? + 8;
            const size = try std.fmt.parseInt(usize, all[n..][0..10], 10);
            how.* = .init();
            const r = try how.decompress(all[n + 21 ..][2 .. size - 4], to);
            return to[0..r.out_produced];
        }
    };
    const back = try a.alloc(u8, 1 << 20);
    // The picture has no words where they are text.
    const bare = try L.bytes(b, "/Subtype /Image", z, back);
    for (bare[0 .. 180 * 30 * 3]) |c| try std.testing.expectEqual(@as(u8, 255), c);
    // The font has what is used, and nothing of the last glyph.
    const f = web_text.Font{ .family = "", .bytes = try L.bytes(b, "/Length1 ", z, back) };
    try std.testing.expectEqual(@as(usize, 16), pdf.part(&f, "loca").?.len);
    try std.testing.expectEqualSlices(u8, S.be(&square)[0..], pdf.part(&f, "glyf").?[0..34]);
    try std.testing.expectEqual(@as(usize, 36 + 16), pdf.part(&f, "glyf").?.len);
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
test "a page is heard after a click" {
    Out.n = 0;
    var o = Out.all;
    o.media = Out.media;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, o);
    defer one.deinit();
    try one.load(
        \\<script>const c=new AudioContext();console.log(c.state);
        \\const o=c.createOscillator(),g=c.createGain();g.gain.value=.5;o.frequency.value=1000;o.connect(g).connect(c.destination);o.start();o.stop(.1);o.onended=()=>console.log('ended',c.currentTime);
        \\const b=new DataView(new ArrayBuffer(9644)),w=(i,s)=>[...s].forEach((x,k)=>b.setUint8(i+k,x.charCodeAt()));
        \\w(0,'RIFF');b.setUint32(4,9636,true);w(8,'WAVEfmt ');b.setUint32(16,16,true);b.setUint16(20,1,true);b.setUint16(22,1,true);b.setUint32(24,48000,true);b.setUint32(28,96000,true);b.setUint16(32,2,true);b.setUint16(34,16,true);w(36,'data');b.setUint32(40,9600,true);
        \\const a=new Audio(URL.createObjectURL(new Blob([b])));a.onended=()=>console.log('end of',a.duration);const play=()=>a.play().then(()=>console.log('plays'),e=>console.log(e.name));play();
        \\c.onstatechange=()=>{console.log(c.state);play()}</script>
    , "https://page.test/");
    turn();
    try said("open\n= suspended\n");
    one.heard(false);
    turn();
    try said("= NotAllowedError\n");
    one.heard(true);
    turn();
    try said("= running\n= plays\n");
    var b: [2 * 4800]i16 = undefined;
    one.sound.?.mix(&b);
    var top: i32 = 0;
    for (b) |x| top = @max(top, @as(i32, @intCast(@abs(@as(i32, x)))));
    try std.testing.expect(top > 15800 and top < 16800);
    one.sound.?.mix(&b);
    turn();
    try said("= ended 0.2\n= end of 0.1\n");
    try one.load("", "https://page.test/two");
    try said("close\n");
}
test "a page inside of the page is heard through it" {
    Out.n = 0;
    var o = Out.all;
    o.media = Out.media;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, o);
    defer one.deinit();
    try one.load(
        \\<iframe srcdoc="<script>const c=new AudioContext(),o=c.createOscillator();o.frequency.value=1000;o.connect(c.destination);o.start();c.onstatechange=()=>console.log(c.state);
        \\navigator.mediaDevices?.getUserMedia({audio:true}).catch(e=>console.log(e.name))</script>"></iframe>
    , "https://page.test/");
    turn();
    try said("open\n= A page inside of the page wanted the microphone or the camera; this viewer gives them only to the page itself.\n= NotAllowedError\n");
    one.heard(true);
    turn();
    try said("= running\n");
    var b: [2 * 4800]i16 = undefined;
    const top = struct {
        fn f(l: []const i16) i32 {
            var t: i32 = 0;
            for (l) |x| t = @max(t, @as(i32, @intCast(@abs(@as(i32, x)))));
            return t;
        }
    }.f;
    one.sound.?.mix(&b);
    try std.testing.expect(top(&b) > 31000);
    one.evaluate("document.querySelector('iframe').remove()");
    turn();
    one.sound.?.mix(&b);
    // (the rest of a block that was mixed before is still heard)
    try std.testing.expectEqual(@as(i32, 0), top(b[2 * 128 ..]));
    try one.load("", "https://page.test/two");
    try said("close\n");
}
test "a microphone is recorded and a camera is shown" {
    Out.n = 0;
    var o = Out.all;
    o.media = Out.media;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, o);
    defer one.deinit();
    const src =
        \\<style>body{margin:0}</style><video id=v style="display:block;width:40px;height:40px"></video><script>console.log(isSecureContext,typeof navigator.mediaDevices);
        \\navigator.mediaDevices?.getUserMedia({audio:true,video:{width:4}}).then(s=>{console.log(s.getTracks().map(t=>t.kind+' '+t.label).join());
        \\const r=new MediaRecorder(new MediaStream(s.getAudioTracks()));r.ondataavailable=async e=>console.log(e.data.type,e.data.size,new DataView(await e.data.arrayBuffer()).getInt16(44,true));r.start();
        \\v.srcObject=s;v.play().then(()=>console.log('film',v.videoWidth,v.videoHeight));s.getVideoTracks()[0].onended=()=>console.log('gone')},e=>console.log(e.name))</script>
    ;
    try one.load(src, "http://page.test/");
    turn();
    try said("= false undefined\n");
    try one.load(src, "http://localhost:3000/");
    turn();
    try said("= true object\nask true true 4\n");
    one.mediaGiven(.{ .id = Out.asked_media, .why = .denied });
    turn();
    try said("= NotAllowedError\n");
    // Nobody waits for this one.
    one.mediaGiven(.{ .id = 9999, .mic = 3 });
    try said("stop 3\n");
    try one.load(src, "http://localhost:3000/");
    turn();
    Out.n = 0;
    one.mediaGiven(.{ .id = Out.asked_media, .mic = 5, .camera = 6, .w = 2, .h = 2, .fps = 30, .mic_name = "Mic", .camera_name = "Cam" });
    turn();
    try said("list\n");
    one.mediaDevices(Out.asked_media, &.{ .{ .camera = false, .id = "m", .name = "Mic" }, .{ .camera = true, .id = "c", .name = "Cam" } });
    turn();
    try said("= audio Mic,video Cam\n");
    const heard = [_]i16{1000} ** 480;
    one.sound.?.feed(5, std.mem.sliceAsBytes(&heard));
    one.mediaPicture(6, &([_]u8{ 200, 200, 200, 255 } ** 4));
    turn();
    try said("open\n");
    one.heard(true);
    turn();
    try said("= film 2 2\n");
    try std.testing.expectEqualSlices(u8, &.{ 200, 200, 200 }, px[(20 * 400 + 20) * 4 ..][0..3]);
    one.mediaEnded(6);
    one.mediaEnded(5);
    turn();
    try said("= gone\n= audio/wav 1004 1000\n");
}
test "too many rules for too many elements" {
    Out.n = 0;
    try one.init(.{ .w = 400, .h = 300, .memory = 256 << 20 }, Out.all);
    defer one.deinit();
    try one.load(
        \\<style id=s></style><b><div class=n id=d></div></b><script>s.textContent='.n b .a{color:red}'.repeat(6000);d.innerHTML='<i class=a></i>'.repeat(6000);setTimeout(()=>console.log('alive'),50)</script>
    , "https://page.test/");
    turn();
    const s = Out.b[0..Out.n];
    try std.testing.expect(std.mem.indexOf(u8, s, "too many rules") != null and std.mem.indexOf(u8, s, "alive") != null);
}
const Fonts = struct {
    const face = @import("kit_face");
    var bad: [8 << 10]u8 = undefined;
};
test "the same font out of WOFF and out of WOFF2" {
    var a = js.heap.Arena{ .region = try js.heap.Region.reserve(256 << 20) };
    defer a.region.release();
    var work = js.heap.Arena{ .region = try js.heap.Region.reserve(256 << 20) };
    defer work.region.release();
    // Libre Barcode 39 (Open Font License), whose second form keeps the shapes
    // apart by what they are of; the first has its tables as they are.
    const old = @embedFile("samples/barcode.woff");
    const new = @embedFile("samples/barcode.woff2");
    const first = Fonts.face.Face.open(try woff.open(old, &a, &work), 0) orelse return error.NoFont;
    const second = Fonts.face.Face.open(try woff.open(new, &a, &work), 0) orelse return error.NoFont;
    try std.testing.expectEqual(first.font.num_glyphs, second.font.num_glyphs);
    var shapes: usize = 0;
    for (0..first.font.num_glyphs) |i| {
        const g: u16 = @intCast(i);
        try std.testing.expectEqual(first.font.advance(g), second.font.advance(g));
        const box = first.font.glyphBox(g);
        try std.testing.expectEqual(box, second.font.glyphBox(g));
        shapes += @intFromBool(box != null);
        // Point by point.
        var p: Seen = .{};
        var q: Seen = .{};
        first.font.outline(g, &p, Seen.Matrix{}, 0);
        second.font.outline(g, &q, Seen.Matrix{}, 0);
        try std.testing.expectEqual(p.sum, q.sum);
    }
    try std.testing.expect(shapes > 20);
    // Damage: an error or a font, and nothing worse.
    for ([_][]const u8{ old, new }) |whole| {
        var i: usize = 0;
        while (i < whole.len) : (i += 5) {
            const mark = a.used;
            if (woff.open(whole[0..i], &a, &work)) |_| {} else |_| {}
            for ([_]u8{ 0, 0xff, whole[i] ^ 0x10 }) |value| {
                const b = Fonts.bad[0..whole.len];
                @memcpy(b, whole);
                b[i] = value;
                const got = woff.open(b, &a, &work) catch continue;
                const f = Fonts.face.Face.open(got, 0) orelse continue;
                for (0..@min(f.font.num_glyphs, 40)) |g| {
                    var p: Seen = .{};
                    f.font.outline(@intCast(g), &p, Seen.Matrix{}, 0);
                }
            }
            a.used = mark;
        }
    }
}
/// A path that only remembers what it was told.
const Seen = struct {
    const Matrix = struct {
        a: f32 = 1,
        b: f32 = 0,
        c: f32 = 0,
        d: f32 = 1,
        tx: f32 = 0,
        ty: f32 = 0,
        pub fn mul(x: @This(), _: @This()) @This() {
            return x;
        }
    };
    xform: Matrix = .{},
    sum: u64 = 0,
    fn tell(s: *Seen, k: u64, x: f32, y: f32) void {
        s.sum = s.sum *% 0x100000001b3 +% k;
        s.sum = s.sum *% 0x100000001b3 +% @as(u32, @bitCast(x + 0.0));
        s.sum = s.sum *% 0x100000001b3 +% @as(u32, @bitCast(y + 0.0));
    }
    pub fn moveTo(s: *Seen, x: f32, y: f32) void {
        s.tell(1, x, y);
    }
    pub fn lineTo(s: *Seen, x: f32, y: f32) void {
        s.tell(2, x, y);
    }
    pub fn quadTo(s: *Seen, cx: f32, cy: f32, x: f32, y: f32) void {
        s.tell(3, cx, cy);
        s.tell(4, x, y);
    }
    pub fn close(s: *Seen) void {
        s.sum = s.sum *% 0x100000001b3 +% 5;
    }
};
test {
    _ = woff;
    _ = @import("brotli.sig");
    _ = @import("space.sig");
    _ = @import("tone.sig");
    _ = @import("mp3.sig");
    _ = @import("sound.sig");
}
