//! svg/parse — SVG's microsyntaxes: numbers, lengths, number lists,
//! transform lists, viewBox/preserveAspectRatio and path data.

const vector = @import("vector");
const Pt = vector.Pt;
const Mat = vector.Mat;
const Poly = vector.Poly;

pub fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

pub fn trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and isWs(s[a])) a += 1;
    while (b > a and isWs(s[b - 1])) b -= 1;
    return s[a..b];
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}

pub fn startsWith(s: []const u8, p: []const u8) bool {
    return s.len >= p.len and eql(s[0..p.len], p);
}

pub fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

pub fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

const pow10 = blk: {
    var t: [39]f64 = undefined;
    var v: f64 = 1;
    for (&t) |*x| {
        x.* = v;
        v *= 10;
    }
    break :blk t;
};

pub const Scanner = struct {
    s: []const u8,
    i: usize = 0,

    pub fn eof(sc: *const Scanner) bool {
        return sc.i >= sc.s.len;
    }
    pub fn peek(sc: *const Scanner) u8 {
        return if (sc.i < sc.s.len) sc.s[sc.i] else 0;
    }
    pub fn skipWs(sc: *Scanner) void {
        while (sc.i < sc.s.len and isWs(sc.s[sc.i])) sc.i += 1;
    }
    /// Whitespace, at most one comma, whitespace.
    pub fn skipSep(sc: *Scanner) void {
        sc.skipWs();
        if (sc.i < sc.s.len and sc.s[sc.i] == ',') {
            sc.i += 1;
            sc.skipWs();
        }
    }

    /// An SVG number (sign, digits, fraction, exponent), or null with the
    /// position unchanged. An `e` not followed by an exponent is left (the
    /// `em`/`ex` units).
    pub fn number(sc: *Scanner) ?f32 {
        const s = sc.s;
        var i = sc.i;
        var neg = false;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) {
            neg = s[i] == '-';
            i += 1;
        }
        var mant: u64 = 0;
        var exp: i32 = 0;
        var digits: u32 = 0;
        var any = false;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            any = true;
            if (digits < 18) {
                mant = mant * 10 + (s[i] - '0');
                if (mant != 0) digits += 1;
            } else exp += 1;
        }
        if (i < s.len and s[i] == '.' and i + 1 < s.len and s[i + 1] >= '0' and s[i + 1] <= '9') {
            i += 1;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
                any = true;
                if (digits < 18) {
                    mant = mant * 10 + (s[i] - '0');
                    if (mant != 0) digits += 1;
                    exp -= 1;
                }
            }
        } else if (i < s.len and s[i] == '.' and any) {
            // "5." is a number followed by a dot that starts the next one.
        }
        if (!any) return null;
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            var j = i + 1;
            var eneg = false;
            if (j < s.len and (s[j] == '+' or s[j] == '-')) {
                eneg = s[j] == '-';
                j += 1;
            }
            if (j < s.len and s[j] >= '0' and s[j] <= '9') {
                var e: i32 = 0;
                while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {
                    if (e < 1000) e = e * 10 + (s[j] - '0');
                }
                exp += if (eneg) -e else e;
                i = j;
            }
        }
        sc.i = i;
        var v: f64 = @floatFromInt(mant);
        if (exp > 0) {
            v *= if (exp < 39) pow10[@intCast(exp)] else 1e38;
        } else if (exp < 0) {
            const ne: i32 = -exp;
            if (ne < 39) v /= pow10[@intCast(ne)] else v = 0;
        }
        if (v > 3.0e38) v = 3.0e38;
        const f: f32 = @floatCast(v);
        return if (neg) -f else f;
    }

    /// A single-character arc flag.
    pub fn flag(sc: *Scanner) ?bool {
        sc.skipWs();
        const c = sc.peek();
        if (c != '0' and c != '1') return null;
        sc.i += 1;
        sc.skipSep();
        return c == '1';
    }
};

pub fn number(s: []const u8) ?f32 {
    var sc = Scanner{ .s = trim(s) };
    const v = sc.number() orelse return null;
    return if (sc.eof()) v else null;
}

pub const Unit = enum { none, px, pt, pc, mm, cm, in_, em, ex, percent };

pub const Length = struct {
    v: f32,
    unit: Unit = .none,

    /// In user units: percentages of `ref`, em/ex from `font_size`.
    pub fn resolve(l: Length, ref: f32, font_size: f32) f32 {
        return switch (l.unit) {
            .none, .px => l.v,
            .pt => l.v * (4.0 / 3.0),
            .pc => l.v * 16,
            .mm => l.v * (96.0 / 25.4),
            .cm => l.v * (96.0 / 2.54),
            .in_ => l.v * 96,
            .em => l.v * font_size,
            .ex => l.v * font_size * 0.5,
            .percent => l.v * ref / 100,
        };
    }
};

pub fn scanLength(sc: *Scanner) ?Length {
    const v = sc.number() orelse return null;
    const s = sc.s[sc.i..];
    const units = [_]struct { []const u8, Unit }{
        .{ "%", .percent }, .{ "px", .px }, .{ "pt", .pt }, .{ "pc", .pc }, .{ "mm", .mm },
        .{ "cm", .cm },     .{ "in", .in_ }, .{ "em", .em }, .{ "ex", .ex },
    };
    for (units) |u| {
        if (s.len >= u[0].len and eqlIgnoreCase(s[0..u[0].len], u[0])) {
            sc.i += u[0].len;
            return .{ .v = v, .unit = u[1] };
        }
    }
    return .{ .v = v };
}

pub fn length(s: []const u8) ?Length {
    var sc = Scanner{ .s = trim(s) };
    const l = scanLength(&sc) orelse return null;
    return if (sc.eof()) l else null;
}

/// Up to out.len numbers separated by whitespace and/or commas; the count.
pub fn numbers(s: []const u8, out: []f32) usize {
    var sc = Scanner{ .s = s };
    var n: usize = 0;
    sc.skipWs();
    while (n < out.len) {
        out[n] = sc.number() orelse break;
        n += 1;
        sc.skipSep();
    }
    return n;
}

/// A transform list. Null when it is malformed (SVG then ignores it).
pub fn transform(s: []const u8) ?Mat {
    var sc = Scanner{ .s = s };
    var m = Mat{};
    while (true) {
        sc.skipSep();
        if (sc.eof()) break;
        const start = sc.i;
        while (sc.i < s.len and ((s[sc.i] >= 'a' and s[sc.i] <= 'z') or (s[sc.i] >= 'A' and s[sc.i] <= 'Z'))) sc.i += 1;
        const name = s[start..sc.i];
        sc.skipWs();
        if (sc.peek() != '(') return null;
        sc.i += 1;
        var a: [6]f32 = undefined;
        var n: usize = 0;
        sc.skipWs();
        while (n < 6) {
            a[n] = sc.number() orelse break;
            n += 1;
            sc.skipSep();
        }
        sc.skipWs();
        if (sc.peek() != ')') return null;
        sc.i += 1;
        var t: Mat = undefined;
        if (eql(name, "matrix") and n == 6) {
            t = .{ .a = a[0], .b = a[1], .c = a[2], .d = a[3], .e = a[4], .f = a[5] };
        } else if (eql(name, "translate") and (n == 1 or n == 2)) {
            t = Mat.translate(a[0], if (n == 2) a[1] else 0);
        } else if (eql(name, "scale") and (n == 1 or n == 2)) {
            t = Mat.scaling(a[0], if (n == 2) a[1] else a[0]);
        } else if (eql(name, "rotate") and (n == 1 or n == 3)) {
            t = Mat.rotate(a[0]);
            if (n == 3) t = Mat.translate(a[1], a[2]).mul(t).mul(Mat.translate(-a[1], -a[2]));
        } else if (eql(name, "skewX") and n == 1) {
            t = Mat.skewX(a[0]);
        } else if (eql(name, "skewY") and n == 1) {
            t = Mat.skewY(a[0]);
        } else return null;
        m = m.mul(t);
    }
    return m;
}

pub const Align = enum { none, min, mid, max };

pub const AspectRatio = struct {
    x: Align = .mid,
    y: Align = .mid,
    slice: bool = false,
};

pub fn aspectRatio(s_in: []const u8) AspectRatio {
    var s = trim(s_in);
    if (startsWith(s, "defer")) s = trim(s[5..]);
    var r = AspectRatio{};
    if (startsWith(s, "none")) return .{ .x = .none, .y = .none };
    if (s.len >= 8 and s[0] == 'x' and s[4] == 'Y') {
        r.x = alignOf(s[1..4]) orelse return .{};
        r.y = alignOf(s[5..8]) orelse return .{};
        r.slice = startsWith(trim(s[8..]), "slice");
    }
    return r;
}

fn alignOf(s: []const u8) ?Align {
    if (eql(s, "Min")) return .min;
    if (eql(s, "Mid")) return .mid;
    if (eql(s, "Max")) return .max;
    return null;
}

pub const ViewBox = struct { x: f32, y: f32, w: f32, h: f32 };

pub fn viewBox(s: []const u8) ?ViewBox {
    var v: [4]f32 = undefined;
    if (numbers(s, &v) != 4) return null;
    if (!(v[2] > 0 and v[3] > 0)) return null;
    return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
}

/// The transform that fits viewBox `vb` into a viewport w x h at (x, y).
pub fn viewBoxTransform(vb: ViewBox, par: AspectRatio, x: f32, y: f32, w: f32, h: f32) Mat {
    var sx = w / vb.w;
    var sy = h / vb.h;
    if (par.x != .none) {
        const s = if (par.slice) @max(sx, sy) else @min(sx, sy);
        sx = s;
        sy = s;
    }
    var tx = x - vb.x * sx;
    var ty = y - vb.y * sy;
    const ex = w - vb.w * sx;
    const ey = h - vb.h * sy;
    switch (par.x) {
        .mid => tx += ex / 2,
        .max => tx += ex,
        else => {},
    }
    switch (par.y) {
        .mid => ty += ey / 2,
        .max => ty += ey,
        else => {},
    }
    return .{ .a = sx, .d = sy, .e = tx, .f = ty };
}

/// Path data into `p` (SVG 1.1 grammar, every command); stops at the first
/// error, keeping what came before it, as SVG says.
pub fn pathData(s: []const u8, p: *Poly) void {
    var sc = Scanner{ .s = s };
    var cur = Pt{};
    var start = Pt{};
    var last_ctrl = Pt{};
    var prev_cmd: u8 = 0;
    var cmd: u8 = 0;
    sc.skipWs();
    while (!sc.eof()) {
        const c = sc.peek();
        if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z')) {
            cmd = c;
            sc.i += 1;
            sc.skipWs();
        } else if (cmd == 0) {
            return;
        } else if (cmd == 'z' or cmd == 'Z') {
            return;
        }
        const rel = cmd >= 'a';
        const base = if (rel) cur else Pt{};
        switch (cmd | 0x20) {
            'm' => {
                const x = sc.number() orelse return;
                sc.skipSep();
                const y = sc.number() orelse return;
                sc.skipSep();
                cur = .{ .x = base.x + x, .y = base.y + y };
                start = cur;
                p.moveTo(cur);
                // Further pairs are lines.
                cmd = if (rel) 'l' else 'L';
            },
            'l' => {
                const x = sc.number() orelse return;
                sc.skipSep();
                const y = sc.number() orelse return;
                sc.skipSep();
                cur = .{ .x = base.x + x, .y = base.y + y };
                p.lineTo(cur);
            },
            'h' => {
                const x = sc.number() orelse return;
                sc.skipSep();
                cur.x = (if (rel) cur.x else 0) + x;
                p.lineTo(cur);
            },
            'v' => {
                const y = sc.number() orelse return;
                sc.skipSep();
                cur.y = (if (rel) cur.y else 0) + y;
                p.lineTo(cur);
            },
            'c' => {
                var v: [6]f32 = undefined;
                for (&v) |*x| {
                    x.* = sc.number() orelse return;
                    sc.skipSep();
                }
                const c1 = Pt{ .x = base.x + v[0], .y = base.y + v[1] };
                const c2 = Pt{ .x = base.x + v[2], .y = base.y + v[3] };
                const q = Pt{ .x = base.x + v[4], .y = base.y + v[5] };
                p.cubicTo(c1, c2, q);
                last_ctrl = c2;
                cur = q;
            },
            's' => {
                var v: [4]f32 = undefined;
                for (&v) |*x| {
                    x.* = sc.number() orelse return;
                    sc.skipSep();
                }
                const pc = prev_cmd | 0x20;
                const c1 = if (pc == 'c' or pc == 's') Pt{ .x = 2 * cur.x - last_ctrl.x, .y = 2 * cur.y - last_ctrl.y } else cur;
                const c2 = Pt{ .x = base.x + v[0], .y = base.y + v[1] };
                const q = Pt{ .x = base.x + v[2], .y = base.y + v[3] };
                p.cubicTo(c1, c2, q);
                last_ctrl = c2;
                cur = q;
            },
            'q' => {
                var v: [4]f32 = undefined;
                for (&v) |*x| {
                    x.* = sc.number() orelse return;
                    sc.skipSep();
                }
                const c1 = Pt{ .x = base.x + v[0], .y = base.y + v[1] };
                const q = Pt{ .x = base.x + v[2], .y = base.y + v[3] };
                p.quadTo(c1, q);
                last_ctrl = c1;
                cur = q;
            },
            't' => {
                var v: [2]f32 = undefined;
                for (&v) |*x| {
                    x.* = sc.number() orelse return;
                    sc.skipSep();
                }
                const pc = prev_cmd | 0x20;
                const c1 = if (pc == 'q' or pc == 't') Pt{ .x = 2 * cur.x - last_ctrl.x, .y = 2 * cur.y - last_ctrl.y } else cur;
                const q = Pt{ .x = base.x + v[0], .y = base.y + v[1] };
                p.quadTo(c1, q);
                last_ctrl = c1;
                cur = q;
            },
            'a' => {
                const rx = sc.number() orelse return;
                sc.skipSep();
                const ry = sc.number() orelse return;
                sc.skipSep();
                const rot = sc.number() orelse return;
                sc.skipSep();
                const large = sc.flag() orelse return;
                const sweep = sc.flag() orelse return;
                const x = sc.number() orelse return;
                sc.skipSep();
                const y = sc.number() orelse return;
                sc.skipSep();
                const q = Pt{ .x = base.x + x, .y = base.y + y };
                p.cur = cur;
                p.arcTo(rx, ry, rot, large, sweep, q);
                cur = q;
            },
            'z' => {
                p.close();
                cur = start;
                sc.skipSep();
            },
            else => return,
        }
        prev_cmd = cmd;
    }
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = @import("std").testing;

test "numbers in SVG's grammar" {
    try testing.expectEqual(@as(?f32, 1.5), number("1.5"));
    try testing.expectEqual(@as(?f32, -0.5), number("-.5"));
    try testing.expectEqual(@as(?f32, 2500), number("2.5e3"));
    try testing.expectApproxEqAbs(@as(f32, 0.0015), number("1.5E-3").?, 1e-9);
    try testing.expectEqual(@as(?f32, null), number("abc"));
    var v: [8]f32 = undefined;
    // "1.5.5" is two numbers; "-1-2" too.
    try testing.expectEqual(@as(usize, 4), numbers("1.5.5-1-2", &v));
    try testing.expectEqual(@as(f32, 0.5), v[1]);
    try testing.expectEqual(@as(f32, -2), v[3]);
    const l = length("2em").?;
    try testing.expectEqual(Unit.em, l.unit);
    try testing.expectEqual(@as(f32, 32), l.resolve(0, 16));
    try testing.expectEqual(@as(f32, 25), length("50%").?.resolve(50, 16));
    try testing.expectApproxEqAbs(@as(f32, 96), length("1in").?.resolve(0, 16), 1e-4);
}

test "transform lists compose left to right" {
    const m = transform("translate(10,20) scale(2) rotate(90)").?;
    const p = m.apply(.{ .x = 1, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 10), p.x, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 22), p.y, 1e-5);
    const r = transform("rotate(180 5 5)").?.apply(.{ .x = 0, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 10), r.x, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 10), r.y, 1e-4);
    try testing.expectEqual(@as(?Mat, null), transform("translate(1,2"));
    const mm = transform("matrix(0.17 0 0 0.17 -1.45 13.13)").?;
    try testing.expectApproxEqAbs(@as(f32, 0.17), mm.a, 1e-6);
}

test "viewBox fitting with preserveAspectRatio" {
    const vb = viewBox("0 0 20 10").?;
    const m = viewBoxTransform(vb, .{}, 0, 0, 100, 100);
    // meet: scale 5, centred vertically (25 px bands).
    try testing.expectEqual(@as(f32, 5), m.a);
    try testing.expectEqual(@as(f32, 25), m.f);
    const s = viewBoxTransform(vb, aspectRatio("xMinYMin slice"), 0, 0, 100, 100);
    try testing.expectEqual(@as(f32, 10), s.a);
    try testing.expectEqual(@as(f32, 0), s.e);
    const n = viewBoxTransform(vb, aspectRatio("none"), 0, 0, 100, 100);
    try testing.expectEqual(@as(f32, 5), n.a);
    try testing.expectEqual(@as(f32, 10), n.d);
}

test "path data: every command, implicit repeats, packed arc flags" {
    var pts: [4096]Pt = undefined;
    var cs: [16]vector.Contour = undefined;
    var p = Poly.init(&pts, &cs);
    p.tol = 0.01;
    pathData("M10 10h20v20H10zm5 5l5 0 0 5z", &p);
    try testing.expectEqual(@as(u32, 2), p.ncont);
    try testing.expect(p.contours[0].closed);
    try testing.expectEqual(@as(u32, 4), p.contours[0].len);
    const c1 = p.contour(1);
    try testing.expectEqual(Pt{ .x = 15, .y = 15 }, c1[0]);
    try testing.expectEqual(Pt{ .x = 20, .y = 15 }, c1[1]);
    try testing.expectEqual(Pt{ .x = 20, .y = 20 }, c1[2]);
    // Arc flags packed with no separators: "a5 5 0 1010 0".
    p.reset();
    pathData("M0 0a5 5 0 1010 0", &p);
    const a = p.contour(0);
    try testing.expectApproxEqAbs(@as(f32, 10), a[a.len - 1].x, 1e-5);
    // Smooth curves reflect the previous control point.
    p.reset();
    pathData("M0 0C0 10 10 10 10 0S20 -10 20 0", &p);
    const b = p.contour(0);
    var miny: f32 = 0;
    for (b) |q| miny = @min(miny, q.y);
    try testing.expect(miny < -7);
    // An error keeps what came before.
    p.reset();
    pathData("M0 0L10 0L10 x", &p);
    try testing.expectEqual(@as(u32, 2), p.contours[0].len);
}
