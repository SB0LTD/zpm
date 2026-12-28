const std = @import("std");
const md = @import("markdown.sig");
const dl = @import("document.sig");
const math = @import("math.sig");
const sample = @import("markdown_test.sig").sample;
const t = std.testing;

// Mono: 0.6 em each. Others: 0.5 em, narrow letters 0.25. Wide scripts 1 em.
fn width(_: *anyopaque, text: []const u8, f: dl.Font) f32 {
    var w: f32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = md.decode(text[i..]);
        i += c.len;
        w += if (f.mono) 0.6 else if (c.cp == 'i' or c.cp == 'l' or c.cp == ' ') 0.25 else if (md.isCjk(c.cp)) 1 else 0.5;
    }
    return w * f.size;
}
fn metrics(_: *anyopaque, f: dl.Font) dl.Metrics {
    return .{ .ascent = f.size * 0.8, .descent = f.size * 0.2 };
}
fn mglyph(_: *anyopaque, _: u21, _: math.Variant, size: f32) math.Metrics {
    return .{ .advance = size / 2, .ascent = size * 0.7, .descent = 0 };
}
fn mtext(_: *anyopaque, s: []const u8, _: math.Variant, size: f32) math.Metrics {
    return .{ .advance = size / 2 * @as(f32, @floatFromInt(s.len)), .ascent = size * 0.7, .descent = size * 0.2 };
}
var dummy: u8 = 0;
const measure: dl.Measure = .{ .ctx = &dummy, .width = width, .metrics = metrics, .math = .{ .ctx = &dummy, .glyph = mglyph, .text = mtext } };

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
        try s.l.update(s.p.doc(), measure, o);
        s.p.settle();
    }
    fn whole(s: *Side, src: []const u8, o: dl.Options) !void {
        s.start();
        try s.feed(src, true, o);
    }
};
var one: Side = .{};
var two: Side = .{};
const wide: dl.Options = .{ .width = 600 };

/// The laid out lines as text, one per line, items joined.
fn read(l: *dl.Layout, out: []u8) []const u8 {
    var n: usize = 0;
    var y: f32 = -1;
    var v = l.visible(0, 1e9);
    while (v.next()) |e| {
        const it = e.item.*;
        if (!it.kind.isText()) continue;
        if (y >= 0) {
            out[n] = if (it.y != y) '\n' else '|';
            n += 1;
        }
        y = it.y;
        var b: [4]u8 = undefined;
        const s = std.mem.trimEnd(u8, l.itemText(it, &b), " ");
        @memcpy(out[n..][0..s.len], s);
        n += s.len;
    }
    return out[0..n];
}

test "lines break at words" {
    var out: [2000]u8 = undefined;
    const s = &one;
    // 15 px: 7.5 per letter, 3.75 per space.
    try s.whole("aaaa bbbb cccc dddd", .{ .width = 70 });
    try t.expectEqualStrings("aaaa bbbb\ncccc dddd", read(&s.l, &out));
    try s.whole("aaaa **bbbb**cc *d*", .{ .width = 70 });
    // A word keeps together across styles.
    try t.expectEqualStrings("aaaa\nbbbb|cc|d", read(&s.l, &out));
    try s.whole("well-known abcdefghijklmnop", .{ .width = 60 });
    try t.expectEqualStrings("well-\nknown\nabcdefgh\nijklmnop", read(&s.l, &out));
    try s.whole("a\nb  \nc", wide);
    try t.expectEqualStrings("a|b\nc", read(&s.l, &out));
    try s.whole("\u{65e5}\u{672c}\u{8a9e}\u{3001}\u{6587}", .{ .width = 47 });
    // No line starts with the comma.
    try t.expectEqualStrings("\u{65e5}\u{672c}\n\u{8a9e}\u{3001}\u{6587}", read(&s.l, &out));
    // Right to left: the first word stands at the right.
    try s.whole("\u{5d0}\u{5d1} **\u{5d2}**", wide);
    const it = s.l.leafItems(s.l.leaves()[0]);
    try t.expect(it[0].x > it[1].x and it[0].x + it[0].w > 599);
}

test "marks, gaps and regions" {
    const s = &one;
    try s.whole("# T\n\n- a\n- [x] b\n  1. c\n\n> q\n>\n> r\n\n```zig main.zig\nfn a() void {}\n\tb\n```\n\n$$x^2$$\n\n---\n", wide);
    var seen: [32]u32 = @splat(0);
    var v = s.l.visible(0, 1e9);
    while (v.next()) |e| seen[@backingInt(e.item.kind)] += 1;
    const n = struct {
        fn of(a: [32]u32, k: dl.ItemKind) u32 {
            return a[@backingInt(k)];
        }
    }.of;
    try t.expectEqual(1, n(seen, .bullet));
    try t.expectEqual(1, n(seen, .checkbox));
    try t.expectEqual(1, n(seen, .number));
    try t.expectEqual(2, n(seen, .quote_bar));
    try t.expectEqual(2, n(seen, .code_line));
    try t.expectEqual(1, n(seen, .math));
    try t.expectEqual(1, n(seen, .rule));
    try t.expectEqual(2, s.l.regions().len);
    const code = s.l.regions()[0];
    try t.expectEqual(.code, code.kind);
    var runs: [32]dl.Layout.Run = undefined;
    for (s.l.leaves()) |leaf| if (leaf.kind == .code) {
        const items = s.l.leafItems(leaf);
        const r = s.l.codeRuns(leaf, items[0], &runs);
        try t.expectEqualStrings("fn", r[0].text);
        try t.expectEqual(.keyword, r[0].kind);
        // The tab moves the text by four columns.
        const r2 = s.l.codeRuns(leaf, items[1], &runs);
        try t.expectApproxEqAbs(4 * 0.6 * items[1].font.size, r2[0].x, 0.01);
        // Runs that do not fit are joined, not lost.
        const r1 = s.l.codeRuns(leaf, items[0], runs[0..2]);
        try t.expect(std.mem.endsWith(u8, r1[1].text, "{}"));
    } else if (leaf.kind == .math) {
        const r = s.l.mathPieces(leaf, s.l.leafItems(leaf)[0]).?;
        try t.expectEqual(2, r.pieces.len);
    };
}

test "code blocks: wrap, height limit, scroll" {
    const s = &one;
    const src = "```\naaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nb\nc\nd\n```\nend";
    try s.whole(src, .{ .width = 200, .max_code_lines = 2 });
    var r = &s.l.regions()[0];
    try t.expectEqual(2, r.hidden);
    try t.expect(r.maxScroll() > 100);
    r.scroll_x = 50;
    const short = s.l.height;
    // Expanded and wrapped, one block by itself.
    s.l.invalidate(0);
    try s.feed(src, true, .{ .width = 200, .max_code_lines = 2, .overrides = &.{.{ .block = 0, .expanded = true }} });
    r = &s.l.regions()[0];
    try t.expectEqual(0, r.hidden);
    try t.expectEqual(50, r.scroll_x);
    try t.expect(s.l.height > short);
    s.l.invalidate(0);
    try s.feed(src, true, .{ .width = 200, .overrides = &.{.{ .block = 0, .wrap = true }} });
    r = &s.l.regions()[0];
    try t.expect(r.wrapped and r.maxScroll() == 0 and r.scroll_x == 0);
}

test "tables: columns, alignment, sideways scrolling" {
    const s = &one;
    try s.whole("| a | b |\n|---|--:|\n| x | long text here |\n| yy | z |\n", wide);
    const ls = s.l.leaves();
    try t.expectEqual(6, ls.len);
    try t.expectEqual(ls[0].x, ls[2].x);
    try t.expectEqual(ls[1].x, ls[5].x);
    try t.expectEqual(ls[2].y, ls[3].y);
    const z = s.l.leafItems(ls[5])[0];
    try t.expectApproxEqAbs(ls[5].x + ls[5].w - 12, z.x + z.w, 0.1);
    try t.expectEqual(0, s.l.regions()[0].maxScroll());
    // Text wraps in its cell when that is enough, else the table scrolls.
    const src = "| aaaaaaaaaaaa bbbbbbbbbbbb | cccccccccccc dddddddddddd | eeeeeeeeeeee |\n|---|---|---|\n| 1 | 2 | 3 |\n";
    try s.whole(src, .{ .width = 420 });
    try t.expectEqual(0, s.l.regions()[0].maxScroll());
    try s.whole(src, .{ .width = 200 });
    const r = &s.l.regions()[0];
    try t.expect(r.maxScroll() > 50);
    const last = s.l.leaves()[5];
    r.scroll_x = r.maxScroll();
    const h = s.l.hit(195, last.y + 10).?;
    try t.expectEqual(5, h.leaf);
}

test "hit, select, copy" {
    const s = &one;
    const src = "Hello **bold** [link](http://x.y) end\n\n- one\n- two\n\n| a | b |\n|---|---|\n| c | d |\n";
    try s.whole(src, wide);
    const d = s.p.doc();
    // Every caret position of every text item is found again.
    var v = s.l.visible(0, 1e9);
    while (v.next()) |e| {
        const it = e.item.*;
        if (it.kind != .text) continue;
        for (it.start..it.end) |at| {
            const x = it.x + width(&dummy, src[it.start..at], it.font) + 0.1;
            try t.expectEqual(at, s.l.hit(x, it.y + it.h / 2).?.offset);
        }
    }
    const link = std.mem.find(u8, src, "link").?;
    const li = for (s.l.leafItems(s.l.leaves()[0])) |it| {
        if (it.start == link) break it;
    } else unreachable;
    const h = s.l.hit(li.x + 2, li.y + 4).?;
    try t.expect(h.inside and h.link != dl.NONE);
    try t.expect(!s.l.hit(590, li.y + 4).?.inside);
    var out: [500]u8 = undefined;
    const all: u32 = src.len;
    try t.expectEqualStrings("Hello bold link end\n\n- one\n- two\n\na\tb\nc\td", try dl.copyPlain(d, 0, all, &out));
    try t.expectEqualStrings(std.mem.trimEnd(u8, src, "\n"), std.mem.trimEnd(u8, try dl.copyMarkdown(d, 0, all, &out), "\n"));
    const bold = std.mem.find(u8, src, "bold").?;
    // Cut in the middle: the marks are closed again.
    try t.expectEqualStrings("**ld** [li](http://x.y)", try dl.copyMarkdown(d, @intCast(bold + 2), @intCast(link + 2), &out));
    try t.expectEqualStrings("ld li", try dl.copyPlain(d, @intCast(bold + 2), @intCast(link + 2), &out));
    const one_at: u32 = @intCast(std.mem.find(u8, src, "one").?);
    try t.expectEqualStrings("**ld** [link](http://x.y) end\n\n- on", try dl.copyMarkdown(d, @intCast(bold + 2), one_at + 2, &out));
    try t.expectError(error.NoSpace, dl.copyPlain(d, 0, all, out[0..5]));
    try t.expectEqual([2]u32{ @intCast(bold), @intCast(bold + 4) }, dl.wordAt(d, @intCast(bold + 1)));
    var boxes: [8]dl.Rect = undefined;
    const r = s.l.rects(@intCast(bold), one_at + 3, 0, 1e9, &boxes).?;
    try t.expectEqual(2, r.len);
    try t.expectEqual(null, s.l.rects(0, all, 0, 1e9, boxes[0..1]));
}

test "find" {
    const s = &one;
    const src = "Foo **ba**r foo\nbar &amp; x\n\n```\nFOO bar\n```\n";
    try s.whole(src, wide);
    const d = s.p.doc();
    var m: [10]dl.Match = undefined;
    // Across styles and line endings, upper and lower case alike.
    const f = dl.find(d, "foo BAR", &m);
    try t.expectEqual(3, f.count);
    try t.expect(!f.more);
    try t.expectEqual(0, m[0].start);
    try t.expectEqualStrings("foo\nbar", src[m[1].start..m[1].end]);
    try t.expectEqual(1, dl.find(d, "bar & x", &m).count);
    const g = dl.find(d, "foo", m[0..2]);
    try t.expect(g.count == 2 and g.more);
    try t.expectEqual(0, dl.find(d, "", &m).count);
    try s.whole("aabaabaaab", wide);
    try t.expectEqual(1, dl.find(s.p.doc(), "aabaaab", &m).count);
}

fn same(a: *Side, b: *Side) !void {
    try t.expectEqual(b.l.height, a.l.height);
    try t.expectEqual(b.l.n_leaves, a.l.n_leaves);
    try t.expectEqual(b.l.n_items, a.l.n_items);
    try t.expectEqual(b.l.n_regions, a.l.n_regions);
    for (a.l.leaves(), b.l.leaves()) |x, y| try t.expectEqual(y, x);
    for (a.l.s.items[0..a.l.n_items], b.l.s.items[0..b.l.n_items]) |x, y| if (!std.meta.eql(x, y)) try t.expectEqual(y, x);
    for (a.l.regions(), b.l.regions()) |x, y| try t.expectEqual(y, x);
}

/// Top to bottom, inside the width, nothing over something else.
fn sound(l: *dl.Layout, w: f32) !void {
    var y: f32 = 0;
    for (l.leaves(), 0..) |leaf, i| {
        if (i == 0 or l.leaves()[i - 1].y != leaf.y or leaf.kind != .cell) try t.expect(leaf.y >= y - 0.01);
        y = leaf.y + leaf.h;
        for (l.leafItems(leaf)) |it| {
            if (it.y < leaf.y - 30 or it.y + it.h > leaf.y + leaf.h + 0.01) {
                std.debug.print("above or below: {any} in {any}\n", .{ it, leaf });
                return error.Outside;
            }
            if (leaf.region == dl.NONE and it.kind != .math and (it.x < -0.01 or it.x + it.w > w + 0.6)) {
                std.debug.print("outside: {any}\n", .{it});
                return error.Outside;
            }
        }
    }
    try t.expect(y <= l.height + 0.01);
}

test "streaming ends in the same layout as the whole" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    const parts = [_][]const u8{ "word ", "two words", "\n", "\n\n", "- ", "1. ", "> ", "  ", "    ", "**", "*", "`", "```\n", "```zig\n", "fn x() {}\n", "/* ", "| a | b |\n|---|---|\n", "| c | dddddddd |\n", "| e ", "$x^2$", "$$", "\\frac{a}{b}", "# ", "[l](u)", "![i](p)", "&amp;", "[^1]", "[^1]: ", "\u{65e5}\u{672c}\u{8a9e}", "\u{5d0}\u{5d1} ", "<b>", "---\n", "- [ ] ", "verylongwordverylongwordverylongword", "[a]: b\n", "[a]", "\t" };
    var buf: [2000]u8 = undefined;
    for (0..4000) |round| {
        var n: usize = 0;
        if (round % 8 == 0) {
            const at = r.uintLessThan(usize, sample.len - 400);
            n = 400;
            @memcpy(buf[0..n], sample[at..][0..n]);
        } else for (0..r.uintLessThan(usize, 50)) |_| {
            const s = parts[r.uintLessThan(usize, parts.len)];
            @memcpy(buf[n..][0..s.len], s);
            n += s.len;
        }
        const o: dl.Options = .{ .width = ([_]f32{ 90, 240, 600 })[r.uintLessThan(usize, 3)], .wrap_code = r.boolean(), .max_code_lines = if (r.boolean()) 3 else 0 };
        one.start();
        var at: usize = 0;
        while (at < n) {
            at = @min(n, at + 1 + r.uintLessThan(usize, 40));
            try one.feed(buf[0..at], false, o);
            // On the way there as well: a fresh layout of the same document.
            if (r.uintLessThan(u8, 4) == 0) {
                two.l = dl.Layout.init(two.lb.storage());
                try two.l.update(one.p.doc(), measure, o);
                same(&one, &two) catch |e| {
                    std.debug.print("round {d}, at {d}:\n{s}\n", .{ round, at, buf[0..at] });
                    return e;
                };
                sound(&one.l, o.width) catch |e| {
                    std.debug.print("round {d}, at {d}, width {d}:\n{s}\n", .{ round, at, o.width, buf[0..at] });
                    return e;
                };
            }
        }
        try one.feed(buf[0..n], true, o);
        try two.whole(buf[0..n], o);
        same(&one, &two) catch |e| {
            std.debug.print("round {d}, end:\n{s}\n", .{ round, buf[0..n] });
            return e;
        };
    }
}

test "every lookup and copy holds on random messages" {
    var prng = std.Random.DefaultPrng.init(12);
    const r = prng.random();
    var buf: [600]u8 = undefined;
    var out: [8000]u8 = undefined;
    var boxes: [900]dl.Rect = undefined;
    var m: [600]dl.Match = undefined;
    const signs = "ab  \n\n*_`|-~>#[]()!$\\&;1.:\t<\xe6\x97\xa5";
    for (0..20000) |_| {
        const n = r.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = signs[r.uintLessThan(usize, signs.len)];
        const src = buf[0..n];
        try one.whole(src, .{ .width = 150 });
        const d = one.p.doc();
        const x: u32 = @intCast(r.uintAtMost(usize, n));
        const y: u32 = @intCast(r.uintAtMost(usize, n));
        const a = @min(x, y);
        const b = @max(x, y);
        _ = try dl.copyPlain(d, a, b, &out);
        _ = try dl.copyMarkdown(d, a, b, &out);
        for (one.l.rects(a, b, 0, 1e9, &boxes).?) |q| try t.expect(q.w >= 0);
        const w = dl.wordAt(d, a);
        try t.expect(w[0] <= w[1] and w[1] <= n);
        _ = one.l.yOf(a);
        const h = one.l.hit(r.float(f32) * 150, r.float(f32) * one.l.height);
        if (h) |v| try t.expect(v.offset <= n);
        const f = dl.find(d, if (r.boolean()) "a" else "ab", &m);
        for (m[0..f.count]) |v| try t.expect(v.start < v.end and v.end <= n);
    }
}

test "visible finds what a full scan finds" {
    const s = &one;
    try s.whole(sample, .{ .width = 300 });
    var y: f32 = 0;
    while (y < s.l.height) : (y += 37) {
        var want: usize = 0;
        for (s.l.leaves()) |leaf| for (s.l.leafItems(leaf)) |it| {
            if (it.kind.isText() and it.y < y + 100 and it.y + it.h > y) want += 1;
        };
        var got: usize = 0;
        var v = s.l.visible(y, y + 100);
        while (v.next()) |e| got += @intFromBool(e.item.kind.isText());
        try t.expectEqual(want, got);
    }
}

var large: [1 << 20]u8 = undefined;
fn now() i96 {
    return std.Io.Timestamp.now(t.io, .awake).nanoseconds;
}
fn ms(from: i96) f64 {
    return @as(f64, @floatFromInt(now() - from)) / 1e6;
}

test "time: 200 KB, whole and streamed" {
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
    const o: dl.Options = .{ .width = 720 };
    one.start();
    try one.p.update(large[0..n], true);
    var at = now();
    try one.l.update(one.p.doc(), measure, o);
    const whole = ms(at);
    at = now();
    var m: [5000]dl.Match = undefined;
    const f = dl.find(one.p.doc(), "the", &m);
    const found = ms(at);
    two.start();
    at = now();
    var worst: f64 = 0;
    var i: usize = 0;
    while (i < n) {
        i = @min(n, i + 20);
        const a = now();
        try two.feed(large[0..i], i == n, o);
        worst = @max(worst, ms(a));
    }
    const stream = ms(at);
    try same(&two, &one);
    std.debug.print("layout: 200 KB whole {d:.2} ms ({d} leaves, {d} items); 10000 updates {d:.1} ms with parsing, slowest {d:.2} ms, {d:.1} leaves each; find {d:.2} ms ({d})\n", .{ whole, one.l.n_leaves, one.l.n_items, stream, worst, @as(f64, @floatFromInt(two.l.work)) / 10000, found, f.count });
}

test "a table that starts to scroll while it grows" {
    // Rows of several widths, one at a time, and a paragraph after them.
    const src = "| a | b |\n|---|---|\n| one | two |\n| three | averylongwordaverylongword |\n| x | y |\n| averylongwordaverylongword | z |\n| 1 | 2 |\n\nEnd\n";
    for ([_]f32{ 100, 260, 300, 600 }) |w| {
        one.start();
        for (1..src.len + 1) |n| {
            try one.feed(src[0..n], n == src.len, .{ .width = w });
            try two.whole(src[0..n], .{ .width = w });
            two.start();
            try two.feed(src[0..n], n == src.len, .{ .width = w });
            try same(&one, &two);
        }
        // Text never stands under the bar.
        const r = one.l.regions()[0];
        for (one.l.leaves()) |leaf| if (leaf.kind == .cell) for (one.l.leafItems(leaf)) |it| {
            if (it.kind == .text and r.maxScroll() > 0) try t.expect(it.y + it.h <= r.y + r.h - 10);
        };
    }
}

test "a wide formula in a line gets smaller, then turns into source" {
    const src = "So $$aaaaaaaaaaaaaaaaaaaaaaaaa$$ is";
    for ([_]f32{ 400, 160, 60 }) |w| {
        try one.whole(src, .{ .width = w });
        try sound(&one.l, w);
        const it = for (one.l.leafItems(one.l.leaves()[0])) |it| {
            if (it.kind == .math or it.kind == .code) break it;
        } else unreachable;
        try t.expectEqual(if (w == 60) dl.ItemKind.code else .math, it.kind);
        try t.expect(it.x >= 0 and it.x + it.w <= w + 0.5);
        if (w == 160) try t.expect(it.font.size < 15 and it.font.size >= 9);
    }
}

test "hostile messages: linear, and a full buffer is an error" {
    const parts = [_][]const u8{ "a", "[", "(", "> ", "- a\n", "-\n", "| a ", "`a` ", "*a* ", "\n", "\xff", "```\n", "$x$ ", "# a\n", "&amp;", "a ", "\u{301}", "\u{65e5}", "![a](b)", "a\n", "\t", "    a\n", "1. ", "<a>" };
    var worst: f64 = 0;
    var which: []const u8 = "";
    for (parts) |p| {
        for (large[0..200_000], 0..) |*c, i| c.* = p[i % p.len];
        one.start();
        one.p.update(large[0..200_000], true) catch continue;
        const at = now();
        one.l.update(one.p.doc(), measure, .{ .width = 500 }) catch |e| try t.expect(one.l.failed.? == e);
        const took = ms(at);
        if (took > worst) {
            worst = took;
            which = p;
        }
        // What was laid out is usable.
        _ = one.l.hit(10, 1e6);
    }
    std.debug.print("layout: slowest hostile 200 KB {d:.1} ms ({f})\n", .{ worst, std.sig.fmtString(which) });
    try t.expect(worst < 500);
    // One long table, code block and paragraph, streamed.
    for ([_][2][]const u8{ .{ "| a | b |\n|---|---|\n", "| c | dd |\n" }, .{ "```zig\n", "const a = 1;\n" } }) |c| {
        var n = c[0].len;
        @memcpy(large[0..n], c[0]);
        one.start();
        const at = now();
        while (n < 60_000) {
            @memcpy(large[n..][0..c[1].len], c[1]);
            n += c[1].len;
            try one.feed(large[0..n], false, wide);
        }
        const took = ms(at);
        std.debug.print("layout: streamed {d} updates of one block in {d:.1} ms\n", .{ (n - c[0].len) / c[1].len, took });
        try t.expect(took < 1000);
    }
    var small: dl.Buffers(.{ .items = 3, .leaves = 8, .regions = 1, .lines = 4 }) = .{};
    var l = dl.Layout.init(small.storage());
    one.start();
    try one.p.update("a\n\nb\n\nc\n\nd\n\ne", true);
    try t.expectError(error.ItemsFull, l.update(one.p.doc(), measure, wide));
    try t.expectEqual(error.ItemsFull, l.failed.?);
}

test "what is spoken of a selection leaves out the code it is cut in" {
    const src = "Before it.\n\n```sig\nconst a = 1;\nconst b = 2;\n```\n\nAfter it.\n";
    try one.whole(src, wide);
    const d = one.p.doc();
    const code: u32 = @intCast(std.mem.find(u8, src, "const b").?);
    const all: u32 = @intCast(src.len);
    try t.expectEqual([2]u32{ 0, all }, dl.outsideCode(d, 0, all));
    // From the middle of the code to the end, and from the start to it.
    const late = dl.outsideCode(d, code, all);
    try t.expectEqualStrings("After it.", std.mem.trim(u8, src[late[0]..late[1]], "`\n"));
    const early = dl.outsideCode(d, 0, code);
    try t.expectEqualStrings("Before it.", std.mem.trim(u8, src[early[0]..early[1]], "\n"));
    // Nothing but code: that is what is wanted.
    try t.expectEqual([2]u32{ code, code + 5 }, dl.outsideCode(d, code, code + 5));
}
