const std = @import("std");
const js = @import("js");
const dom = @import("dom.sig");
const html = @import("html.sig");
const css = @import("css.sig");
const st = @import("style.sig");
const cascade = @import("cascade.sig");
const text = @import("text.sig");
const testing = std.testing;

const Bed = struct {
    var vm: js.Vm = undefined;
    var doc: dom.Doc = undefined;
    var cas: cascade.Cascade = undefined;
    fn load(src: []const u8) !void {
        try vm.init(.{ .memory = 64 << 20, .host = .{ .trace_object = dom.Doc.trace } });
        vm.heap.hold += 1;
        doc = .{ .vm = &vm };
        try doc.init(&vm);
        try cas.init(&doc);
        try cas.sheets.add(@embedFile("ua.css"), .ua);
        var p = html.Parser.init(&doc, src);
        while (try p.go()) |_| {}
        if (doc.find(.style)) |n| {
            const t = (try doc.textOf(n)).chars();
            const S = struct {
                var b: [8192]u8 = undefined;
            };
            try cas.sheets.add(js.strings.toUtf8(t, &S.b), .author);
        }
    }
    fn dump() ![]const u8 {
        const s = try doc.html(doc.node, true);
        const S = struct {
            var b: [65536]u8 = undefined;
        };
        return js.strings.toUtf8(s.chars(), &S.b);
    }
    fn style(id: []const u8) !*st.Style {
        const n = dom.Doc.byId(doc.node, try js.strings.atom(&vm, id)) orelse return error.NotThere;
        return cascade.Cascade.of(n) orelse error.NoStyle;
    }
};

test "a page becomes a tree" {
    try Bed.load("<!doctype html><title>x &amp; y</title><p>one<p>two <b>bold <i>both</b> it</i><table><tr><td>1<td>2</table><ul><li>a<li>b</ul>");
    defer Bed.vm.deinit();
    try testing.expectEqualStrings("<!DOCTYPE html><html><head><title>x &amp; y</title></head><body><p>one</p><p>two <b>bold <i>both</i></b><i> it</i></p><table><tbody><tr><td>1</td><td>2</td></tr></tbody></table><ul><li>a</li><li>b</li></ul></body></html>", try Bed.dump());
}

test "styles" {
    try Bed.load(
        \\<style>:root{--c:#ff0000;--p:calc(2px + 3px)} .a{color:var(--c);padding:var(--p) 10%} #x.a{margin:0 auto}
        \\ .a:hover{color:blue} p>b,p b.z{font-weight:900} @media (min-width:700px){#x{display:flex;gap:1rem}}
        \\ .btn{&:first-child{width:50%} background:linear-gradient(90deg,red,blue 50%)} #x::before{content:"hi"}</style>
        \\<div id=x class=a style="font-size:2em"><button id=b class=btn>k</button><p id=p>t<b id=bb>b</b></p></div>
    );
    defer Bed.vm.deinit();
    try Bed.cas.restyle();
    const x = try Bed.style("x");
    try testing.expectEqual(st.Color{ 1, 0, 0, 1 }, x.color);
    try testing.expectEqual(@as(f32, 32), x.size);
    try testing.expectEqual(st.Display.flex, x.display);
    try testing.expectEqual(@as(f32, 5), x.padding[0].get(null).?);
    try testing.expectEqual(@as(f32, 10), x.padding[1].pct);
    try testing.expectEqual(st.Len.Kind.auto, x.margin[1].kind);
    try testing.expect(x.before != null);
    try testing.expectEqual(@as(f32, 16), x.col_gap.px);
    const b = try Bed.style("b");
    try testing.expectEqual(@as(f32, 50), b.width.pct);
    try testing.expectEqual(@as(usize, 1), b.bg.len);
    try testing.expectEqual(@as(f32, 900), (try Bed.style("bb")).weight);
    try testing.expectEqual(st.Display.block, (try Bed.style("p")).display);
}
test {
    _ = &text.Text.shape;
    _ = &text.Text.glyphMask;
    _ = &text.Text.metrics;
    _ = &text.Text.digit;
    _ = &text.Text.layers;
    _ = &text.Text.lookOf;
}

test "boxes find their places" {
    const layout = @import("layout.sig");
    const boxes = @import("boxes.sig");
    try Bed.load(
        \\<style>body{margin:0;font:16px/20px x} #r{display:flex;gap:10px;height:100px} #r>div{flex:1} #r>#c{width:100px;flex:none;margin:auto 0;height:20px}
        \\ #g{display:grid;grid-template-columns:repeat(3,1fr);gap:5px} #abs{position:absolute;right:10px;bottom:20px;width:30px;height:40px}
        \\ .m{margin:20px;height:10px}</style>
        \\<div id=r><div id=a></div><div id=c></div><div id=b></div></div>
        \\<div id=g><i id=g1></i><i id=g2></i><i id=g3></i><i id=g4 style="height:7px"></i></div>
        \\<div class=m id=m1></div><div class=m id=m2></div><div id=abs></div>
        \\<table id=t><tr><td id=t1 width=100>x<td>y</table>
    );
    defer Bed.vm.deinit();
    try Bed.cas.restyle();
    const S = struct {
        var a: js.heap.Arena = .{};
        var t: text.Text = .{};
        fn natural(_: ?*anyopaque, _: *dom.Node) ?boxes.Natural {
            return null;
        }
        fn at(id: []const u8, w: [4]f32) !void {
            const n = dom.Doc.byId(Bed.doc.node, try js.strings.atom(&Bed.vm, id)).?;
            const b = boxes.of(n).?;
            try testing.expectEqual(w, [4]f32{ b.x, b.y, b.w, b.h });
        }
    };
    S.a.region = try js.heap.Region.reserve(64 << 20);
    try S.t.init(&S.a);
    var u = boxes.Builder{ .a = &S.a, .doc = &Bed.doc, .natural = S.natural };
    const root = try u.page(Bed.cas.root.?);
    var l = layout.Layout{ .a = &S.a, .text = &S.t, .vw = 800, .vh = 600 };
    try l.page(root);
    try S.at("a", .{ 0, 0, 340, 100 });
    try S.at("c", .{ 350, 40, 100, 20 });
    try S.at("b", .{ 460, 0, 340, 100 });
    try S.at("g2", .{ 268.33334, 0, 263.33334, 0 });
    try S.at("g4", .{ 0, 5, 263.33334, 7 });
    try S.at("m1", .{ 20, 132, 760, 10 });
    try S.at("m2", .{ 20, 162, 760, 10 });
    try S.at("abs", .{ 760, 540, 30, 40 });
}
