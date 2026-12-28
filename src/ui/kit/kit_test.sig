//! Tests of the kit's text layer and of the demo page (software).

const std = @import("std");
const canvas = @import("canvas.sig");
const canvas_soft = @import("canvas_soft.sig");
const text = @import("text.sig");
const uni = @import("unicode.sig");
const page = @import("demo_page.sig");

const testing = std.testing;
const Rect = canvas.Rect;
const white = canvas.Color{ 1, 1, 1, 1 };

const S = struct {
    var t: text.System = undefined;
    var ready = false;
    var st: canvas.Storage(.{}) = .{};
    var images: canvas.Images = .{};
    var pictures: page.Pictures = undefined;
    var px: [page.WIDTH * page.HEIGHT * 4]u8 = undefined;
};

fn sys(system_fonts: bool) !*text.System {
    if (!S.ready) {
        try S.t.init();
        try S.pictures.init(&S.images);
        S.ready = true;
    }
    S.t.useSystemFonts(system_fonts);
    return &S.t;
}

/// What a line shows from left to right, one code point per character.
fn shows(t: *text.System, s: []const u8, line: [2]usize, want: []const u8) !void {
    _ = try t.lineWidth(s, line, .{});
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    for (t.vis[0..t.n_vis]) |v| {
        const c = t.clusters[v.c];
        // (a mirrored bracket by the glyph it shows)
        var cp = c.first_cp;
        if (v.rtl) {
            const m = @import("bidi.sig").mirrorOf(cp);
            const f = t.items[c.first];
            if (m != cp and c.n == 1 and f.code == t.faces[f.face].font.glyphIndex(m)) cp = m;
        }
        n += uni.encode(cp, buf[n..][0..4]);
    }
    try testing.expectEqualStrings(want, buf[0..n]);
}

fn whole(s: []const u8) [2]usize {
    return .{ 0, s.len };
}

test "lines show in visual order" {
    const t = try sys(false);
    try shows(t, "hello", .{ 0, 5 }, "hello");
    try shows(t, "שלום", whole("שלום"), "םולש");
    try shows(t, "abc שלום def", whole("abc שלום def"), "abc םולש def");
    try shows(t, "שלום abc עולם", whole("שלום abc עולם"), "םלוע abc םולש");
    try shows(t, "מחיר 1,234 שח", whole("מחיר 1,234 שח"), "חש 1,234 ריחמ");
    try shows(t, "שלום (עולם)!", whole("שלום (עולם)!"), "!(םלוע) םולש");
}

test "a wrapped right-to-left paragraph keeps its direction on every line" {
    const t = try sys(false);
    const s = "שלום abc def ghi jkl";
    var lines: [8]text.Line = undefined;
    const n = try t.wrap(s, .{}, 70, &lines);
    try testing.expect(n > 1);
    for (lines[0..n]) |l| try testing.expect(t.isRtl(s, l.start));
    // A line of Latin words alone still sits on the right.
    const last = lines[n - 1];
    const x = try t.lineX(s, last, .{}, 0, 200, .start);
    try testing.expectApproxEqAbs(200 - last.width, x, 0.1);
    try testing.expect(!t.isRtl("abc\nשלום", 0));
    try testing.expect(t.isRtl("abc\nשלום", 4));
}

test "wrapping covers every byte, never exceeds the width, cuts long words" {
    const t = try sys(true);
    const all = [_][]const u8{ page.paragraph, page.hebrew, page.code, "", "\n", "a\n\nb\n", "   lead", "中文没有空格也会在任何地方换行，对吧？真的是这样吗", "👩‍💻👩‍💻👩‍💻👩‍💻👩‍💻👩‍💻👩‍💻", "العربية متصلة ١٢٣ في سطر طويل جدا" };
    for (all) |s| {
        for ([_]f32{ 1, 30, 77, 200, 1e6 }) |w| {
            var it = t.wrapper(s, .{}, w);
            var at: usize = 0;
            var last = false;
            while (try it.next()) |l| {
                try testing.expect(!last or l.start == at);
                try testing.expectEqual(at, l.start);
                try testing.expect(l.end >= l.start);
                // Too wide only when one character is.
                if (l.width > w + 0.02) try testing.expect(uni.next(s, l.start + blanks(s[l.start..l.end])) >= l.end - blanksEnd(s[l.start..l.end]));
                at = l.end;
                if (l.last and at < s.len) at += 1;
                last = l.last;
            }
            try testing.expectEqual(s.len, at);
        }
    }
    var lines: [2]text.Line = undefined;
    try testing.expectError(error.TooManyLines, t.wrap("a\nb\nc", .{}, 100, &lines));
    try testing.expectEqual(@as(usize, 1), try t.wrap("", .{}, 100, &lines));
    try testing.expectEqual(@as(usize, 2), try t.wrap("x\n", .{}, 100, &lines));
}

fn blanks(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and (s[n] == ' ' or s[n] == '\t')) n += 1;
    return n;
}
fn blanksEnd(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and (s[s.len - 1 - n] == ' ' or s[s.len - 1 - n] == '\t')) n += 1;
    return n;
}

test "a click on a caret finds it again, in every script" {
    const t = try sys(true);
    const all = [_][]const u8{ "AVATAR files", "שלום עולם", "abc שלום def", "שלום abc 123 עולם", "a👩‍💻b👋🏽", "e\u{301}a\u{308}", "العربية متصلة", "\tx\ty", "中文 abc" };
    for (all) |s| {
        const line = whole(s);
        var at: usize = 0;
        while (true) {
            const x = try t.caretX(s, line, at, .{});
            const hit = try t.hitTest(s, line, x, .{});
            // (at a change of direction two carets share a place)
            try testing.expectApproxEqAbs(x, try t.caretX(s, line, hit, .{}), 0.01);
            try testing.expect(at == 0 or hit == uni.next(s, uni.prev(s, hit)));
            if (at == s.len) break;
            at = uni.next(s, at);
        }
    }
}

test "a click before the first letter that reads the other way" {
    const t = try sys(false);
    const s = "abc שלום";
    const line = whole(s);
    // Past the right end: before the first Hebrew letter, not after it.
    const w = t.measure(s, .{});
    try testing.expectEqual(@as(usize, 4), try t.hitTest(s, line, w + 20, .{}));
    try testing.expectEqual(@as(usize, 6), try t.hitTest(s, line, try t.caretX(s, line, 6, .{}), .{}));
    // The same for a Latin word in a Hebrew line.
    const r = "שלום abc";
    try testing.expectEqual(@as(usize, 9), try t.hitTest(r, whole(r), -20, .{}));
}

test "arrow keys walk a mixed line from edge to edge" {
    const t = try sys(false);
    const s = "abc שלום def";
    const line = whole(s);
    var at: usize = 0;
    var x = try t.caretX(s, line, at, .{});
    var steps: usize = 0;
    while (true) {
        const to = try t.caretStep(s, line, at, .right, .{});
        if (to == at) break;
        const nx = try t.caretX(s, line, to, .{});
        try testing.expect(nx > x);
        x = nx;
        at = to;
        steps += 1;
    }
    try testing.expectEqual(s.len, at);
    try testing.expect(steps >= 11);
    while (true) {
        const to = try t.caretStep(s, line, at, .left, .{});
        if (to == at) break;
        const nx = try t.caretX(s, line, to, .{});
        try testing.expect(nx < x);
        x = nx;
        at = to;
    }
    try testing.expectEqual(@as(usize, 0), at);
}

test "a selection across directions has two parts; all of it is the line" {
    const t = try sys(false);
    const s = "abc שלום def";
    var spans: [8]text.Span = undefined;
    const w = t.measure(s, .{});
    try testing.expectEqual(@as(usize, 1), try t.selection(s, whole(s), 0, s.len, .{}, &spans));
    try testing.expectApproxEqAbs(w, spans[0].w, 0.05);
    // "c של": the Latin part and, apart from it, the right of the Hebrew.
    try testing.expectEqual(@as(usize, 2), try t.selection(s, whole(s), 2, 8, .{}, &spans));
    try testing.expect(spans[1].x > spans[0].x + spans[0].w + 1);
    try testing.expectError(error.TooManySpans, t.selection(s, whole(s), 2, 8, .{}, spans[0..1]));
    try testing.expectEqual(@as(usize, 0), try t.selection(s, whole(s), 3, 3, .{}, &spans));
}

test "sequences are one character, and one picture where the font has it" {
    const t = try sys(true);
    const one = t.measure("👩", .{});
    if (t.missing > 0) return error.SkipZigTest;
    for ([_][]const u8{ "👩‍💻", "👋🏽", "❤️", "1️⃣", "👨‍❤️‍👨" }) |s| {
        try testing.expectEqual(s.len, uni.next(s, 0));
        try testing.expectApproxEqAbs(one, t.measure(s, .{}), 3);
    }
    // Families are put together from several glyphs.
    const family = t.measure("👨‍👩‍👧‍👦", .{});
    try testing.expect(family > 0.8 * one and family < 1.6 * one);
    // Without the system's fonts: parts, never nothing.
    _ = try sys(false);
    try testing.expect(t.measure("👩‍💻", .{}) > 0);
    try testing.expect(t.measure("🇮🇱", .{}) > 0);
}

test "a character without a glyph is drawn as a box and counted" {
    const t = try sys(false);
    var l = S.st.list();
    try l.begin(400, 60, 1);
    t.beginFrame();
    const before = t.missing;
    const w = try t.draw(&l, 10, 30, "a\u{4E2D}\u{1}b\u{10FFFD}", .{}, white);
    try testing.expectEqual(before + 3, t.missing);
    try testing.expectEqual(@as(u32, 0x10FFFD), t.last_missing);
    try testing.expect(w > t.measure("ab", .{}) + 25);
    try testing.expectEqual(@as(usize, 5), l.commands()[0].count);
    try testing.expect(!t.hasGlyph(0x4E2D) and t.hasGlyph(0x5D0));
    // Broken UTF-8 shows replacement characters.
    try testing.expect(t.measure("\xFF\xFE", .{}) > 0);
}

test "Arabic letters join: narrower than their isolated forms" {
    const t = try sys(true);
    if (!t.hasGlyph(0x628)) return error.SkipZigTest;
    var apart: f32 = 0;
    const s = "بيت";
    var at: usize = 0;
    while (at < s.len) {
        const e = uni.next(s, at);
        apart += t.measure(s[at..e], .{});
        at = e;
    }
    try testing.expect(t.measure(s, .{}) < apart - 2);
    // Lam-alef: one glyph, still two caret stops.
    const la = "لا";
    try testing.expect(t.measure(la, .{}) > 0);
    try testing.expectEqual(la.len, try t.hitTest(la, whole(la), 0, .{}));
}

test "marks take no room; Hangul letters become syllables" {
    const t = try sys(true);
    try testing.expectApproxEqAbs(t.measure("e", .{}), t.measure("e\u{301}", .{}), 0.6);
    try testing.expectApproxEqAbs(t.measure("ש", .{}), t.measure("ש\u{5C1}\u{5B8}", .{}), 0.01);
    if (t.hasGlyph(0xAC01)) try testing.expectApproxEqAbs(t.measure("\u{AC01}", .{}), t.measure("\u{1100}\u{1161}\u{11A8}", .{}), 0.01);
}

test "fit leaves room for the ellipsis and cuts between characters" {
    const t = try sys(true);
    const s = "ab👩‍💻cd and more";
    var w: f32 = 0;
    while (w < 200) : (w += 3) {
        const f = t.fit(s, .{}, w);
        if (!f.cut) {
            try testing.expectEqual(s.len, f.len);
            continue;
        }
        try testing.expect(f.len == 0 or t.measure(s[0..f.len], .{}) + t.measure("…", .{}) <= w + 0.02);
        try testing.expect(f.len <= 2 or f.len >= 13);
    }
    try testing.expect(t.fit("one\ntwo", .{}, 1000).cut);
}

test "text longer than a line can be: an error, not a cut; wrapping takes it" {
    const t = try sys(false);
    const long = struct {
        var s: [40_000]u8 = undefined;
    };
    for (&long.s, 0..) |*c, i| c.* = if (i % 9 == 8) ' ' else 'a';
    try testing.expectError(error.LineTooLong, t.lineWidth(&long.s, whole(&long.s), .{}));
    try testing.expect(t.measure(&long.s, .{}) > 40_000);
    var it = t.wrapper(&long.s, .{}, 500);
    var at: usize = 0;
    while (try it.next()) |l| {
        try testing.expectEqual(at, l.start);
        try testing.expect(l.width <= 500.02);
        at = l.end;
    }
    try testing.expectEqual(long.s.len, at);
}

test "many sizes: the atlas makes room between frames, or says it is full" {
    const t = try sys(false);
    var l = S.st.list();
    const before = t.atlas.evictions;
    var size: f32 = 20;
    for (0..120) |_| {
        t.beginFrame();
        try l.begin(1000, 200, 2);
        _ = try t.draw(&l, 0, 150, "ABCDEFGHIJKLMNOPQRSTUVWXYZ", .{ .size = size }, white);
        size += 0.75;
    }
    try testing.expect(t.atlas.evictions > before);
    t.beginFrame();
    var full = false;
    size = 60;
    for (0..200) |_| {
        try l.begin(1000, 200, 2);
        _ = t.draw(&l, 0, 150, "ABCDEFGHIJKLMNOPQRSTUVWXYZ", .{ .size = size }, white) catch |e| {
            try testing.expectEqual(error.AtlasFull, e);
            full = true;
            break;
        };
        size += 0.75;
    }
    try testing.expect(full);
    // The next frame is fine again.
    t.beginFrame();
    try l.begin(1000, 200, 1);
    _ = try t.draw(&l, 0, 100, "fine", .{}, white);
}

test "damaged and hostile strings" {
    const t = try sys(true);
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var l = S.st.list();
    const pool = [_]u32{ 'a', ' ', '\t', 0x5D0, 0x5B8, 0x628, 0x644, 0x627, 0x64E, 0x200D, 0xFE0F, 0x1F469, 0x1F3FD, 0x20E3, 0x1F1EE, 0x202E, 0x2067, 0x2069, 0x300, '(', 0x1100, 0x1161, 0x4E2D, 0xE0061, 0x10FFFF, 0 };
    for (0..400) |round| {
        var buf: [200]u8 = undefined;
        var n: usize = 0;
        while (n + 4 < 160) {
            if (round % 4 == 0) {
                buf[n] = r.int(u8);
                n += 1;
            } else n += uni.encode(pool[r.uintLessThan(usize, pool.len)], buf[n..][0..4]);
        }
        const s = buf[0..n];
        t.beginFrame();
        try l.begin(600, 100, 1.5);
        const line = whole(s);
        const w = try t.drawLine(&l, 5, 50, s, line, .{}, white);
        try testing.expect(w >= 0);
        const hit = try t.hitTest(s, line, w / 2, .{});
        _ = try t.caretStep(s, line, hit, .left, .{});
        var it = t.wrapper(s, .{}, 60);
        var at: usize = 0;
        while (try it.next()) |x| {
            try testing.expect(x.start >= at and x.end >= x.start);
            at = x.end;
        }
    }
}

test "a chosen family is used for its own text only, and can be taken back" {
    const t = try sys(false);
    defer _ = t.setFamily(.interface, &.{});
    const word = "Wide words";
    const usual = t.measure(word, .{});
    const title = t.measure(word, .{ .heading = true, .weight = .bold });
    const code = t.measure(word, .{ .mono = true });
    const mono = text.FontFile{ .bytes = @embedFile("assets/fonts/SourceCodePro-Regular.ttf") };
    try testing.expect(t.setFamily(.interface, &.{ null, mono, null, null }));
    try testing.expectApproxEqAbs(code, t.measure(word, .{}), 0.01);
    try testing.expectApproxEqAbs(code, t.measure(word, .{ .heading = true, .weight = .bold }), 0.01);
    // What the chosen face lacks still comes from the bundled ones.
    try testing.expect(t.hasGlyph(0x5D0));
    try testing.expect(!t.setFamily(.interface, &.{ null, null, null, null }));
    try testing.expect(!t.setFamily(.interface, &.{ null, .{ .bytes = "not a font" }, null, null }));
    try testing.expectApproxEqAbs(code, t.measure(word, .{}), 0.01);
    try testing.expect(t.setFamily(.interface, &.{}));
    try testing.expect(t.setFamily(.heading, &.{ null, mono, null, null }));
    try testing.expectApproxEqAbs(usual, t.measure(word, .{}), 0.01);
    try testing.expectApproxEqAbs(code, t.measure(word, .{ .heading = true, .weight = .bold }), 0.01);
    try testing.expect(t.setFamily(.heading, &.{}));
    try testing.expectApproxEqAbs(title, t.measure(word, .{ .heading = true, .weight = .bold }), 0.01);
    const inter = text.FontFile{ .bytes = @embedFile("assets/fonts/Inter-Regular.ttf") };
    try testing.expect(t.setFamily(.code, &.{ null, inter, null, inter }));
    try testing.expectApproxEqAbs(usual, t.measure(word, .{ .mono = true }), 0.01);
    try testing.expect(t.setFamily(.code, &.{}));
    // The text of chats by itself.
    try testing.expect(t.setFamily(.reading, &.{ null, mono, null, null }));
    try testing.expectApproxEqAbs(usual, t.measure(word, .{}), 0.01);
    try testing.expectApproxEqAbs(code, t.measure(word, .{ .reading = true }), 0.01);
    try testing.expect(t.setFamily(.reading, &.{}));
    try testing.expectApproxEqAbs(usual, t.measure(word, .{ .reading = true }), 0.01);
}

test "joined signs keep the columns" {
    const t = try sys(false);
    defer t.setLigatures(true);
    const wide = t.measure("a => b != c", .{ .mono = true });
    t.setLigatures(false);
    try testing.expectApproxEqAbs(wide, t.measure("a => b != c", .{ .mono = true }), 0.01);
}

test "without smoothing a glyph has hard edges" {
    const t = try sys(false);
    defer t.setSmooth(true);
    t.setSmooth(false);
    var l = S.st.list();
    t.beginFrame();
    try l.begin(100, 40, 1);
    _ = try t.draw(&l, 5, 30, "So", .{ .size = 24 }, white);
    try l.end();
    const target = try canvas_soft.Target.init(S.px[0 .. 100 * 40 * 4], 100, 40);
    target.clear(.{ 0, 0, 0, 1 });
    try canvas_soft.render(&l, &S.images, &t.atlas, target);
    var lit: usize = 0;
    var i: usize = 0;
    while (i < 100 * 40 * 4) : (i += 4) {
        try testing.expect(S.px[i] == 0 or S.px[i] == 255);
        lit += @intFromBool(S.px[i] == 255);
    }
    try testing.expect(lit > 50);
}

test "the demo page draws; its text is all there" {
    const t = try sys(true);
    var l = S.st.list();
    t.beginFrame();
    try l.begin(page.WIDTH, page.HEIGHT, 1);
    try page.draw(&l, t, &S.pictures);
    try l.end();
    const target = try canvas_soft.Target.init(&S.px, page.WIDTH, page.HEIGHT);
    target.clear(.{ 0, 0, 0, 1 });
    try canvas_soft.render(&l, &S.images, &t.atlas, target);
    var i: usize = 3;
    while (i < S.px.len) : (i += 4) try testing.expect(S.px[i] >= 254);
}
