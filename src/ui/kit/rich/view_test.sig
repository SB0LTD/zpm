//! `view` with the kit's real fonts (the system's are left out, so that every
//! computer gives the same result).

const std = @import("std");
const canvas = @import("../canvas.sig");
const text = @import("../text.sig");
const md = @import("markdown.sig");
const dl = @import("document.sig");
const math = @import("math.sig");
const signs = @import("signs.sig");
const view = @import("view.sig");
const t = std.testing;

const BIG = 1 << 18;
const Side = struct {
    pb: md.Buffers(md.Caps.forBytes(BIG)) = undefined,
    lb: dl.Buffers(.{ .items = 1 << 17, .leaves = 1 << 16, .regions = 1 << 13, .lines = 1 << 17 }) = undefined,
    p: md.Parser = undefined,
    l: dl.Layout = undefined,

    fn start(s: *Side) void {
        s.p = md.Parser.init(s.pb.storage());
        s.l = dl.Layout.init(s.lb.storage());
    }
    fn feed(s: *Side, src: []const u8, final: bool, o: dl.Options) !void {
        try s.p.update(src, final);
        try s.l.update(s.p.doc(), fonts.measure(), o);
        s.p.settle();
    }
    fn whole(s: *Side, src: []const u8, o: dl.Options) !void {
        ready();
        s.start();
        try s.feed(src, true, o);
    }
};
var one: Side = .{};
var two: Side = .{};
var sys: text.System = undefined;
var fonts: view.Fonts = undefined;
var is_ready = false;
var storage: canvas.Storage(.{}) = .{};
var output: view.OutputBuffers(512, 1 << 15) = undefined;
var last: view.Output = undefined;
var large: [BIG]u8 = undefined;

fn ready() void {
    if (!is_ready) {
        sys.init() catch unreachable;
        sys.useSystemFonts(false);
        is_ready = true;
    }
    fonts = view.Fonts.init(&sys);
}

/// Draw the message at the top of a page and return the list.
fn paint(s: *Side, w: f32, h: f32, o: view.Options) !canvas.List {
    sys.beginFrame();
    var l = storage.list();
    try l.begin(@intFromFloat(w), @intFromFloat(h), 1);
    last = output.output();
    try view.draw(&l, &fonts, &s.l, o, &last);
    try l.end();
    return l;
}

const page: view.Options = .{ .x = 0, .y = 0 };

fn offsetOf(src: []const u8, part: []const u8) u32 {
    return @intCast(std.mem.find(u8, src, part).?);
}

/// The box of a source range that stands on one line in one piece.
fn boxOf(l: *dl.Layout, a: u32, b: u32) !dl.Rect {
    var buf: [8]dl.Rect = undefined;
    const r = l.rects(a, b, 0, 1e9, &buf).?;
    try t.expectEqual(1, r.len);
    return r[0];
}

test "styled runs of a mixed paragraph stand in reading order" {
    // Aleph, bet and so on stand for themselves: a Hebrew sentence, with
    // bold, code and English in it, reads from the right.
    const src = "\u{5D0}\u{5D1} **\u{5D2}\u{5D3} \u{5D4}** `x = 1` \u{5D5}\u{5D6} *one two* 12.5 \u{5D7}\u{5D8}.";
    try one.whole(src, .{ .width = 700 });
    const order = [_][]const u8{ "\u{5D0}\u{5D1}", "\u{5D2}\u{5D3}", "\u{5D4}", "x = 1", "\u{5D5}\u{5D6}", "12.5", "two", "one", "\u{5D7}\u{5D8}", "." };
    var x: f32 = 701;
    for (order, 0..) |w, i| {
        // (the number after the English words belongs to them)
        const at = offsetOf(src, w);
        const from = if (i == 9) @as(u32, src.len - 1) else at;
        const r = try boxOf(&one.l, from, from + @as(u32, @intCast(w.len)));
        t.expect(r.x + r.w <= x + 0.6) catch |e| {
            std.debug.print("{s}: {any}, before it {d}\n", .{ w, r, x });
            return e;
        };
        x = r.x;
    }
    // Its first letter is at the right edge.
    const first = try boxOf(&one.l, 0, 2);
    try t.expectApproxEqAbs(700, first.x + first.w, 1);
    // The other way round: Hebrew with bold in it inside an English line.
    const src2 = "Say \u{5D0}\u{5D1} **\u{5D2}\u{5D3}** \u{5D4}\u{5D5} now";
    try one.whole(src2, .{ .width = 700 });
    x = -1;
    for ([_][]const u8{ "Say", "\u{5D4}\u{5D5}", "\u{5D2}\u{5D3}", "\u{5D0}\u{5D1}", "now" }) |w| {
        const at = offsetOf(src2, w);
        const r = try boxOf(&one.l, at, at + @as(u32, @intCast(w.len)));
        try t.expect(r.x >= x - 0.6);
        x = r.x + r.w;
    }
}

const mixed =
    \\# Mixed שלום *title*
    \\
    \\An English line with **bold words**, `code()` and עברית **מודגשת** `x` ועוד inside, then more words to fill the line (סוף).
    \\
    \\- פריט עם **bold** ועם `code` ומספר 123
    \\- Second [a link](https://example.com) end
    \\
    \\| שם | value |
    \\|---|---|
    \\| אבג | **12** |
    \\
    \\```
    \\let שלום = "x"; // עולם
    \\```
;

test "every letter is found by the pointer, in both directions" {
    for ([_]f32{ 640, 230 }) |width| {
        try one.whole(mixed, .{ .width = width });
        var seen: usize = 0;
        var v = one.l.visible(0, 1e9);
        while (v.next()) |e| {
            const it = e.item.*;
            if (it.kind != .text and it.kind != .code and it.kind != .code_line) continue;
            var at = it.start;
            while (at < it.end) {
                const next = at + md.decode(mixed[at..]).len;
                defer at = next;
                var buf: [4]dl.Rect = undefined;
                const r = one.l.rects(at, next, 0, 1e9, &buf).?;
                // Blanks at the end of a line take no room.
                if (r.len == 0 or r[0].w < 1) continue;
                try t.expectEqual(1, r.len);
                const y = r[0].y + r[0].h / 2;
                const left = one.l.hit(r[0].x + r[0].w * 0.2, y).?.offset;
                const right = one.l.hit(r[0].x + r[0].w * 0.8, y).?.offset;
                const ok = (left == at and right == next) or (left == next and right == at);
                if (!ok) {
                    std.debug.print("{d}..{d} \"{s}\" at {any} in {any}: {d}, {d}\n", .{ at, next, mixed[at..next], r[0], it, left, right });
                    return error.NotFound;
                }
                const hebrew = mixed[at] == 0xD7;
                if (hebrew) try t.expect(left == next);
                if (std.ascii.isAlphabetic(mixed[at])) try t.expect(left == at);
                seen += 1;
            }
        }
        try t.expect(seen > 180);
    }
}

test "select with the pointer and copy" {
    try one.whole(mixed, .{ .width = 640 });
    const d = one.p.doc();
    const a = offsetOf(mixed, "bold words");
    const b = offsetOf(mixed, "ועוד inside");
    const ra = try boxOf(&one.l, a, a + 1);
    const rb = try boxOf(&one.l, b, b + 2);
    // Press left of the b, let go right of the vav: before that letter.
    const from = one.l.hit(ra.x + 0.5, ra.y + 5).?.offset;
    const to = one.l.hit(rb.x + rb.w - 0.5, rb.y + 5).?.offset;
    try t.expectEqual(a, from);
    try t.expectEqual(b, to);
    var out: [400]u8 = undefined;
    try t.expectEqualStrings("bold words, code() and עברית מודגשת x ", try dl.copyPlain(d, from, to, &out));
    try t.expectEqualStrings("**bold words**, `code()` and עברית **מודגשת** `x` ", try dl.copyMarkdown(d, from, to, &out));
    var l = try paint(&one, 640, 600, .{ .x = 0, .y = 0, .selection = .{ to, from } });
    const with = l.n_cmds;
    l = try paint(&one, 640, 600, page);
    try t.expect(with > l.n_cmds);
}

test "a right-to-left message that grows ends as the whole one" {
    const src = "\n\nEnd.\n\n" ++ mixed ++ "\n\n> ציטוט **מודגש** (abc) `d`\n\nسلام **عليكم** `code` نص\n";
    for ([_]f32{ 200, 500 }) |width| {
        ready();
        one.start();
        var at: usize = 0;
        while (at < src.len) {
            at = @min(src.len, at + 7);
            try one.feed(src[0..at], false, .{ .width = width });
        }
        try one.feed(src, true, .{ .width = width });
        try two.whole(src, .{ .width = width });
        try t.expectEqual(two.l.height, one.l.height);
        try t.expectEqual(two.l.n_items, one.l.n_items);
        for (one.l.s.items[0..one.l.n_items], two.l.s.items[0..two.l.n_items]) |x, y| if (!std.meta.eql(x, y)) try t.expectEqual(y, x);
    }
}

test "measuring goes on after an error, and tells" {
    ready();
    const m = fonts.measure();
    @memset(large[0..20_000], 'a');
    const line = large[0..20_000];
    const f: dl.Font = .{ .size = 15 };
    try t.expect(m.width(m.ctx, line, f) > 10_000);
    try t.expectEqual(null, fonts.failed);
    const x = m.caret.?(m.ctx, line, 10_000, f);
    try t.expectApproxEqRel(m.width(m.ctx, line, f) / 2, x, 0.01);
    try t.expectEqual(error.LineTooLong, fonts.failed.?);
    try t.expectApproxEqAbs(10_000, @as(f32, @floatFromInt(m.offset.?(m.ctx, line, x, f))), 3);
    try t.expectEqual(2, fonts.failures);
    // The ends need no layout.
    fonts.failed = null;
    try t.expectEqual(0, m.caret.?(m.ctx, line, 0, f));
    try t.expectEqual(null, fonts.failed);
    // From the right.
    const r: dl.Font = .{ .size = 15, .rtl = true };
    const heb = "\u{5D0}\u{5D1}\u{5D2}";
    const w = m.width(m.ctx, heb, r);
    try t.expectApproxEqAbs(w, m.caret.?(m.ctx, heb, 0, r), 0.01);
    try t.expectApproxEqAbs(0, m.caret.?(m.ctx, heb, 6, r), 0.01);
    try t.expect(m.caret.?(m.ctx, heb, 2, r) < w);
    try t.expectEqual(0, m.offset.?(m.ctx, heb, w + 5, r));
    try t.expectEqual(6, m.offset.?(m.ctx, heb, -5, r));
}

const things =
    \\See [the docs](https://example.com/a%20b) and [bad](javascript:alert) with a note[^n].
    \\
    \\- [x] Done task
    \\
    \\```py title="a/b:c.py"
    \\x = 1
    \\y = 2
    \\z = 3
    \\w = "a long line that is wider than the block is, for sure it is wider"
    \\```
    \\
    \\| a | b |
    \\|---|---|
    \\| 1 | 2 |
    \\
    \\![alt](pic.png)
    \\
    \\[^n]: The note.
;

fn element(action: view.Action) !view.Element {
    for (last.list()) |e| if (e.action == action) return e;
    std.debug.print("no {t}\n", .{action});
    return error.NoSuchElement;
}

test "what can be used is reported with role, label and place" {
    const o: dl.Options = .{ .width = 400, .max_code_lines = 3 };
    try one.whole(things, o);
    _ = try paint(&one, 400, 900, page);
    const link = try element(.open_link);
    try t.expectEqualStrings("the docs", link.label);
    try t.expectEqualStrings("https://example.com/a%20b", link.value);
    try t.expect(link.enabled and link.role == .link);
    for (last.list()) |e| if (e.action == .open_link and std.mem.eql(u8, e.label, "bad")) try t.expect(!e.enabled);
    // It is under the pointer where it is drawn.
    const c: canvas.Vec2 = .{ .x = link.rect.x + 4, .y = link.rect.y + 4 };
    try t.expectEqual(link.id, last.at(c.x, c.y).?.id);
    try t.expectEqual(link.link, view.hit(&one.l, page, c.x, c.y).?.link);
    const note = try element(.to_footnote);
    try t.expect(note.enabled and one.p.doc().blocks[note.block].kind == .footnote);
    try t.expectEqual(offsetOf(things, "n]."), (try element(.from_footnote)).at);
    const task = try element(.task);
    try t.expect(task.checked == true and !task.enabled);
    try t.expectEqualStrings("Done task", task.label);
    try t.expectEqual(false, (try element(.wrap_code)).checked.?);
    const fold = try element(.fold_code);
    try t.expectEqualStrings("Show 1 more line", fold.label);
    try t.expectEqual(false, fold.expanded.?);
    try t.expect(!(try element(.copy_table)).shown);
    try t.expectEqualStrings("alt", (try element(.open_image)).label);
    var name: [32]u8 = undefined;
    try t.expectEqualStrings("b_c.py", view.fileName(one.p.doc(), fold.block, &name));
    // The table's buttons show while the pointer is on it.
    const table = one.l.regions()[(try element(.copy_table)).region];
    _ = try paint(&one, 400, 900, .{ .x = 0, .y = 0, .pointer = .{ .x = table.x + 5, .y = table.y + 5 } });
    try t.expect((try element(.copy_table)).shown);

    // Unfolded, the long line needs a scroll bar.
    try one.l.update(one.p.doc(), fonts.measure(), .{ .width = 400, .max_code_lines = 3, .overrides = &.{.{ .block = fold.block, .expanded = true }} });
    one.l.invalidate(fold.block);
    try one.l.update(one.p.doc(), fonts.measure(), .{ .width = 400, .max_code_lines = 3, .overrides = &.{.{ .block = fold.block, .expanded = true }} });
    _ = try paint(&one, 400, 900, page);
    try t.expectEqualStrings("Show fewer lines", (try element(.fold_code)).label);
    try t.expectEqual(fold.id, (try element(.fold_code)).id);
    const bar = try element(.scroll);
    const r = &one.l.regions()[bar.region];
    try t.expectEqual(0, view.scrollAt(r.*, bar.rect, bar.rect.x));
    try t.expectEqual(r.maxScroll(), view.scrollAt(r.*, bar.rect, bar.rect.right()));
    r.scroll_x = r.maxScroll();
    _ = try paint(&one, 400, 900, page);
    try t.expectEqualStrings("100%", (try element(.scroll)).value);

    // Too many of them is an error, never a shorter list.
    var few: [3]view.Element = undefined;
    var chars: [1000]u8 = undefined;
    for ([_]view.Output{ .{ .elements = &few, .chars = &chars }, .{ .elements = &output.elements, .chars = chars[0..5] } }) |small| {
        var out = small;
        var l = storage.list();
        try l.begin(400, 900, 1);
        try t.expectError(error.OutputFull, view.draw(&l, &fonts, &one.l, page, &out));
    }
}

test "ids stay while a message grows" {
    ready();
    one.start();
    const o: dl.Options = .{ .width = 400 };
    const src = things ++ "\n\nMore [links](http://x.y).\n";
    try one.feed(src[0 .. offsetOf(src, "z = 3") + 5], false, o);
    _ = try paint(&one, 400, 900, page);
    const link = try element(.open_link);
    const copy = try element(.copy_code);
    try one.feed(src, true, o);
    // Further down the page as well.
    _ = try paint(&one, 400, 900, .{ .x = 10, .y = -20 });
    try t.expectEqual(copy.id, (try element(.copy_code)).id);
    _ = try paint(&one, 400, 900, page);
    try t.expectEqual(link.id, (try element(.open_link)).id);
    // No two are the same.
    for (last.list(), 0..) |a, i| for (last.list()[0..i]) |b| try t.expect(a.id != b.id);
}

test "only what shows is drawn" {
    // A line of code of 200 KB, and 200 KB of paragraphs.
    var w: std.Io.Writer = .fixed(&large);
    try w.writeAll("```\n");
    for (0..40_000) |_| try w.writeAll("abcd ");
    try w.writeAll("\n```\n");
    try one.whole(w.buffered(), .{ .width = 600 });
    one.l.regions()[0].scroll_x = 500_000;
    var l = try paint(&one, 600, 400, page);
    try t.expect(l.n_glyphs > 50 and l.n_glyphs < 160);
    w = .fixed(&large);
    for (0..1000) |i| try w.print("Paragraph {d} with **some** [words](http://a.b/{d}) in it, `code` too.\n\n", .{ i, i });
    try one.whole(w.buffered(), .{ .width = 600 });
    l = try paint(&one, 600, 400, .{ .x = 0, .y = -20_000 });
    try t.expect(l.n_glyphs > 300 and l.n_glyphs < 1000);
    try t.expect(last.n >= 9 and last.n <= 13);
}

fn over(a: canvas.Color, b: canvas.Color) canvas.Color {
    const k = a[3];
    return .{ a[0] * k + b[0] * (1 - k), a[1] * k + b[1] * (1 - k), a[2] * k + b[2] * (1 - k), 1 };
}

test "text can be read in both looks" {
    for ([_]*const view.Look{ &view.Look.dark, &view.Look.light }) |c| {
        const code = over(c.code_fill, c.surface);
        try t.expect(@abs(code[0] - c.code_solid[0]) < 0.02 and @abs(code[2] - c.code_solid[2]) < 0.02);
        for (c.syntax, 0..) |s, i| t.expect(canvas.contrast(s, code) >= 4.5) catch |e| {
            std.debug.print("syntax colour {d}: {d:.2}\n", .{ i, canvas.contrast(s, code) });
            return e;
        };
        const pairs = [_][2]canvas.Color{
            .{ c.text, c.surface },                    .{ c.muted, c.surface },                    .{ c.link, c.surface },
            .{ c.warn, c.surface },                    .{ c.chip_text, over(c.chip, c.surface) },  .{ c.muted, over(c.chip, c.surface) },
            .{ c.muted, over(c.code_head, code) },     .{ c.text, over(c.table_head, c.surface) }, .{ c.text, over(c.marked, c.surface) },
            .{ c.text, over(c.selection, c.surface) }, .{ c.text, over(c.found, c.surface) },      .{ c.link, over(c.selection, c.surface) },
        };
        for (pairs, 0..) |p, i| t.expect(canvas.contrast(p[0], p[1]) >= 4.5) catch |e| {
            std.debug.print("pair {d}: {d:.2}\n", .{ i, canvas.contrast(p[0], p[1]) });
            return e;
        };
    }
}

test "formulas have a shape for every sign without other fonts" {
    ready();
    const f = fonts.measure().math.?;
    var missing: usize = 0;
    for ([_]u21{ 0x2200, 0x2203, 0x2208, 0x2209, 0x222A, 0x2229, 0x2286, 0x2282, 0x21D2, 0x21D4, 0x2192, 0x2211, 0x220F, 0x222B, 0x222C, 0x222E, 0x2295, 0x2297, 0x2A01, 0x22C3, 0x2261, 0x223C, 0x221D, 0x226A, 0x2202, 0x2207, 0x221E, 0x210F, 0x2205, 0x2225, 0x27E8, 0x230A }) |cp| {
        const g = f.glyph(f.ctx, cp, .roman, 20);
        try t.expect(g.advance > 2 and g.advance < 50 and g.ascent + g.descent > 0);
        missing += @intFromBool(signs.find(cp) == null and !sys.hasGlyph(cp) and cp != 0x210F and (cp < 0x222C or cp > 0x222F));
    }
    // (fences are strokes of `math`)
    try t.expect(missing <= 2);
}

fn now() i96 {
    return std.Io.Timestamp.now(t.io, .awake).nanoseconds;
}
fn ms(from: i96) f64 {
    return @as(f64, @floatFromInt(now() - from)) / 1e6;
}

test "time: a message of 200 KB with the real fonts" {
    const sample = @import("markdown_test.sig").sample;
    var n: usize = 0;
    while (n < 200_000) {
        const k = @min(sample.len, 200_000 - n);
        @memcpy(large[n..][0..k], sample[0..k]);
        n += k;
        if (n < 200_000) {
            large[n] = '\n';
            n += 1;
        }
    }
    ready();
    one.start();
    try one.p.update(large[0..n], true);
    const o: dl.Options = .{ .width = 720, .max_code_lines = 24 };
    var at = now();
    try one.l.update(one.p.doc(), fonts.measure(), o);
    const whole = ms(at);
    var frame: [3]f64 = undefined;
    var glyphs: usize = 0;
    for (&frame, [_]f32{ 0, 0.5, 1 }) |*f, k| {
        const y = k * (one.l.height - 1000);
        _ = try paint(&one, 720, 1000, .{ .x = 0, .y = -y });
        at = now();
        for (0..50) |_| glyphs = (try paint(&one, 720, 1000, .{ .x = 0, .y = -y, .cursor = 1, .pointer = .{ .x = 300, .y = 500 } })).n_glyphs;
        f.* = ms(at) / 50;
    }
    var m: [5000]dl.Match = undefined;
    const found = dl.find(one.p.doc(), "e", &m);
    at = now();
    for (0..50) |_| _ = try paint(&one, 720, 1000, .{ .x = 0, .y = -5000, .matches = m[0..found.count], .selection = .{ 0, @intCast(n) } });
    const lit = ms(at) / 50;
    // Growing by a word at a time.
    two.start();
    var worst: f64 = 0;
    var sum: f64 = 0;
    var i: usize = 0;
    while (i < n) {
        i = @min(n, i + 20);
        const a = now();
        try two.feed(large[0..i], i == n, o);
        worst = @max(worst, ms(a));
        sum += ms(a);
    }
    std.debug.print("200 KB, {d:.0} px high: layout {d:.1} ms; drawing 720 x 1000 at the top {d:.3} ms, middle {d:.3} ms, end {d:.3} ms ({d} glyphs), all selected and {d} matches {d:.3} ms; {d} updates {d:.4} ms each, slowest {d:.2} ms; {d} failures\n", .{ one.l.height, whole, frame[0], frame[1], frame[2], glyphs, found.count, lit, n / 20, sum / @as(f64, @floatFromInt(n / 20)), worst, fonts.failures });
}
