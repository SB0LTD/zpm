const std = @import("std");
const math = @import("math.sig");
const t = std.testing;

/// Every character is half an em wide; letters rise 0.7 and signs drop 0.2.
fn glyph(_: *anyopaque, cp: u21, _: math.Variant, size: f32) math.Metrics {
    const deep = cp == '(' or cp == ')' or cp == 'y' or cp == 'g' or cp == '{' or cp == ']' or cp == '|';
    return .{ .advance = size * 0.5, .ascent = size * 0.7, .descent = if (deep) size * 0.2 else 0 };
}
fn text(_: *anyopaque, s: []const u8, _: math.Variant, size: f32) math.Metrics {
    return .{ .advance = size * 0.5 * @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(s) catch s.len)), .ascent = size * 0.7, .descent = size * 0.2 };
}
var dummy: u8 = 0;
const font: math.Font = .{ .ctx = &dummy, .glyph = glyph, .text = text };
var ws: math.Workspace(8192, 8192) = .{};

fn set(src: []const u8) !math.Result {
    return math.layout(ws.storage(), src, font, .{ .size = 10, .display = true });
}

var out: [4096]u8 = undefined;
/// The characters from left to right, for a look at what was read.
fn read(src: []const u8) ![]const u8 {
    const r = try set(src);
    var n: usize = 0;
    for (r.pieces) |p| {
        var b: [4]u8 = undefined;
        const s: []const u8 = switch (p.kind) {
            .glyph => b[0..try std.unicode.utf8Encode(p.cp, &b)],
            .text => p.text,
            .unknown => try std.fmt.bufPrint(out[2048..], "?{s}?", .{p.text}),
            .rule => "-",
            .frame => "#",
            .stretch => try std.fmt.bufPrint(out[2048..], "<{u}>", .{p.cp}),
        };
        @memcpy(out[n..][0..s.len], s);
        n += s.len;
    }
    return out[0..n];
}

test "what is read" {
    const cases = [_][2][]const u8{
        .{ "x^2+y_1", "x2+y1" },
        .{ "\\frac{a}{b}", "ab-" },
        .{ "\\frac12", "12-" },
        .{ "{a \\over b+c}", "ab+c-" },
        .{ "\\alpha\\to\\infty", "α→∞" },
        .{ "\\sin x + \\operatorname{foo}(y)", "sinx+foo(y)" },
        .{ "\\text{if } x \\ge 0", "if x≥0" },
        .{ "\\sum_{i=1}^n i", "∑ni=1i" },
        .{ "\\left( x \\right]", "x(]" },
        .{ "\\mathbb{R}^n", "Rn" },
        .{ "\\foo{x} + 1", "?\\foo?x+1" },
        .{ "\\not= \\not\\in \\notin", "≠∉∉" },
        .{ "f''(x)", "f′′(x)" },
        .{ "f'^2", "f′2" },
        .{ "a \\bmod n", "amodn" },
        .{ "\\{ a \\mid b \\}", "{a∣b}" },
        .{ "50\\% % comment\n x", "50%x" },
        .{ "\\overbrace{a}^{n}", "a<⏞>n" },
        .{ "\\hat{x} \\bar y", "xˆy¯" },
        .{ "a } b", "a?}?b" },
        .{ "{a & b}", "a?&?b" },
        .{ "\\frac{a", "a-" },
        .{ "x_", "x" },
        .{ "\\text{50\\% off}", "50% off" },
        .{ "\\begin{foo} x", "?\\begin{foo}?x" },
        .{ "", "" },
    };
    var bad = false;
    for (cases) |c| {
        const got = try read(c[0]);
        if (!std.mem.eql(u8, got, c[1])) {
            bad = true;
            std.debug.print("{s}\n  want {s}\n  got  {s}\n", .{ c[0], c[1], got });
        }
    }
    try t.expect(!bad);
}

fn find(r: math.Result, cp: u21) math.Piece {
    for (r.pieces) |p| if (p.cp == cp) return p;
    unreachable;
}
fn ofKind(r: math.Result, k: math.PieceKind) math.Piece {
    for (r.pieces) |p| if (p.kind == k) return p;
    unreachable;
}

test "where things stand" {
    // Scripts: smaller, raised, lowered.
    var r = try set("x^a_b");
    try t.expect(find(r, 'a').y < -3 and find(r, 'b').y > 1);
    try t.expectEqual(7, find(r, 'a').size);
    try t.expectEqual(find(r, 'a').x, find(r, 'b').x);
    // The bar is on the axis, between the two, and as wide as the wider.
    r = try set("\\frac{abc}{d}");
    const bar = ofKind(r, .rule);
    try t.expect(find(r, 'a').y < bar.y and find(r, 'd').y > bar.y);
    try t.expect(bar.w >= 15);
    try t.expectApproxEqAbs(find(r, 'b').x, find(r, 'd').x, 0.01);
    // Limits stand above and below in display style and beside it in text.
    r = try set("\\sum_{b}^{a} x");
    try t.expect(find(r, 'a').y < -8 and find(r, 'b').y > 4);
    try t.expect(find(r, 'a').x < find(r, 'x').x and find(r, 'b').x < find(r, 'x').x);
    r = try math.layout(ws.storage(), "\\sum_{b}^{a} x", font, .{ .size = 10 });
    try t.expect(find(r, 'a').x > find(r, 0x2211).x + 4);
    // Fences grow with what they hold, and nothing is lost inside.
    r = try set("\\left(\\frac{\\frac{a}{b}}{\\frac{c}{d}}\\right)");
    try t.expect(ofKind(r, .stretch).h > 22);
    r = try set("(x)");
    for (r.pieces) |p| try t.expectEqual(math.PieceKind.glyph, p.kind);
    // A wide limit moves its operator; no piece starts left of the origin.
    r = try set("\\max_{abcdefgh} x");
    for (r.pieces) |p| try t.expect(p.x >= -0.001);
    // Roots cover their content.
    r = try set("\\sqrt[3]{x+1}");
    try t.expect(ofKind(r, .rule).w > 14 and find(r, '3').y < 0);
    // Binary and unary minus differ in spacing.
    const two = (try set("a-b")).box.w;
    const one = (try set("-b")).box.w;
    try t.expect(two - one > 5 + 4);
}

test "matrices, cases, aligned" {
    var r = try set("\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}");
    try t.expectEqual(find(r, 'a').y, find(r, 'b').y);
    try t.expectEqual(find(r, 'a').x, find(r, 'c').x);
    try t.expect(find(r, 'c').y - find(r, 'a').y >= 12 - 0.01);
    try t.expect(find(r, '(').x < find(r, 'a').x and find(r, ')').x > find(r, 'b').x);
    r = try set("f = \\begin{cases} a & x > 0 \\\\ -bbb & \\text{else} \\end{cases}");
    try t.expect(find(r, '{').h > 20);
    r = try set("\\begin{aligned} a &= b \\\\ ccc &= d \\end{aligned}");
    // Right-aligned before the sign, left-aligned after it.
    var eq: [2]f32 = undefined;
    var n: usize = 0;
    for (r.pieces) |p| if (p.cp == '=') {
        eq[n] = p.x;
        n += 1;
    };
    try t.expectEqual(2, n);
    try t.expectApproxEqAbs(eq[0], eq[1], 0.01);
    r = try set("\\begin{array}{c|r} a & b \\\\ \\hline c & ddd \\end{array}");
    var rules: u32 = 0;
    for (r.pieces) |p| rules += @intFromBool(p.kind == .rule);
    try t.expectEqual(2, rules);
    try t.expect(find(r, 'b').x > find(r, 'd').x);
}

test "pieces lie inside the box" {
    const list = [_][]const u8{
        "\\int_0^\\infty e^{-x^2}\\,dx = \\frac{\\sqrt{\\pi}}{2}",
        "\\left\\langle \\frac{a}{b} \\middle| c \\right\\rangle",
        "\\underbrace{a+b}_{n} \\overline{xyz} \\widehat{ab} \\vec{v}",
        "\\xrightarrow[abc]{f} \\boxed{x^2} \\binom{n}{k}",
        "\\lim_{n\\to\\infty} \\prod_{k=1}^{n} \\bigg( x \\bigg)",
    };
    for (list) |s| {
        const r = try set(s);
        try t.expectEqual(0, r.unknown);
        for (r.pieces) |p| {
            try t.expect(p.x >= -0.6 and p.x + p.w <= r.box.w + 0.6);
            const top = if (p.kind == .glyph or p.kind == .text) p.y else p.y;
            try t.expect(top >= -r.box.ascent - 0.6);
            if (p.kind != .glyph and p.kind != .text) try t.expect(p.y + p.h <= r.box.descent + 0.6);
            const st = math.strokes(p);
            for (st.points[0..st.count]) |q| try t.expect(std.math.isFinite(q.x) and std.math.isFinite(q.y));
        }
    }
}

test "a formula that is still arriving" {
    const whole = "\\begin{pmatrix} \\frac{a}{b^2} & \\sqrt{x} \\\\ \\left( y \\right) & \\text{z} \\end{pmatrix} + \\sum_{i=0}^{n} i";
    for (0..whole.len) |n| {
        const r = try math.layout(ws.storage(), whole[0..n], font, .{ .size = 10, .display = true, .partial = true });
        try t.expectEqual(0, r.unknown);
    }
}

test "letters of the mathematical block" {
    try t.expectEqual(0x1D465, math.alphabet('x', .italic));
    try t.expectEqual(0x210E, math.alphabet('h', .italic));
    try t.expectEqual(0x211D, math.alphabet('R', .double));
    try t.expectEqual(0x1D400, math.alphabet('A', .bold));
    try t.expectEqual(0x1D7CF, math.alphabet('1', .bold));
    try t.expectEqual('+', math.alphabet('+', .bold));
}

fn now() i96 {
    return std.Io.Timestamp.now(t.io, .awake).nanoseconds;
}
var big: [1 << 20]u8 = undefined;

test "random and hostile formulas end, or say why not" {
    var prng = std.Random.DefaultPrng.init(21);
    const r = prng.random();
    const parts = [_][]const u8{ "{", "}", "^", "_", "\\frac", "\\left(", "\\right)", "\\middle|", "\\begin{matrix}", "\\end{matrix}", "&", "\\\\", "\\sqrt[", "]", "x", "\\over", "\\text{", "$", "\\hat", "\\sum", "\\limits", "'", "\\", "\xff", "é", "\\begin{array}{c|", "\\hline", "\\not", "\\binom", "[1em]", " ", "\\substack{", "\\big", "\\color{red}", "\\foo", "\\displaystyle", "%", "\n" };
    var buf: [400]u8 = undefined;
    var errors: [4]u32 = @splat(0);
    for (0..20000) |_| {
        var n: usize = 0;
        for (0..r.uintLessThan(usize, 40)) |_| {
            const s = parts[r.uintLessThan(usize, parts.len)];
            @memcpy(buf[n..][0..s.len], s);
            n += s.len;
        }
        const res = math.layout(ws.storage(), buf[0..n], font, .{ .size = 10, .display = r.boolean(), .partial = r.boolean() }) catch |e| {
            errors[
                switch (e) {
                    error.TooDeep => 0,
                    error.NodesFull => 1,
                    error.PiecesFull => 2,
                    error.CellsFull => 3,
                }
            ] += 1;
            continue;
        };
        try t.expect(std.math.isFinite(res.box.w) and std.math.isFinite(res.box.ascent) and res.box.descent > -1000);
    }
    try t.expectEqual(0, errors[1] + errors[2] + errors[3]);
    var worst: f64 = 0;
    for (parts) |s| {
        for (&big, 0..) |*c, i| c.* = s[i % s.len];
        const a = now();
        _ = math.layout(ws.storage(), &big, font, .{ .size = 10, .display = true }) catch {};
        worst = @max(worst, @as(f64, @floatFromInt(now() - a)) / 1e6);
    }
    std.debug.print("math: slowest 1 MiB formula {d:.1} ms\n", .{worst});
    try t.expect(worst < 500);
}
