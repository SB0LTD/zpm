//! svg/color — CSS colour values: the 148 named colours, `transparent`,
//! #rgb/#rgba/#rrggbb/#rrggbbaa, rgb()/rgba() and hsl()/hsla() (comma or
//! space syntax, numbers or percentages, `/ alpha`), and `color()` in
//! srgb, srgb-linear and display-p3 (converted to sRGB, clipped).
//! `currentColor` is the caller's (see `parse`'s result).

const parse = @import("parse.sig");

/// Straight RGBA, 0..1.
pub const Rgba = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,
};

pub const Parsed = union(enum) {
    rgba: Rgba,
    current,
};

/// How `color(display-p3 ...)` values are taken.
pub const P3Mode = enum {
    /// Converted to sRGB (what a colour-managed sRGB display shows).
    convert,
    /// The numbers used as sRGB values (what Figma exports mean by them
    /// when they repeat a hex fallback).
    as_srgb,
    /// Treated as unsupported: an earlier declaration (the hex fallback)
    /// stands.
    ignore,
};

pub fn parseColor(s_in: []const u8, p3: P3Mode) ?Parsed {
    const s = parse.trim(s_in);
    if (s.len == 0) return null;
    if (s[0] == '#') return if (hex(s[1..])) |c| .{ .rgba = c } else null;
    if (parse.eqlIgnoreCase(s, "currentColor")) return .current;
    if (parse.eqlIgnoreCase(s, "transparent")) return .{ .rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
    const paren = indexOf(s, '(');
    if (paren) |pi| {
        if (s[s.len - 1] != ')') return null;
        const name = parse.trim(s[0..pi]);
        const args = s[pi + 1 .. s.len - 1];
        if (parse.eqlIgnoreCase(name, "rgb") or parse.eqlIgnoreCase(name, "rgba")) return if (rgbFn(args)) |c| .{ .rgba = c } else null;
        if (parse.eqlIgnoreCase(name, "hsl") or parse.eqlIgnoreCase(name, "hsla")) return if (hslFn(args)) |c| .{ .rgba = c } else null;
        if (parse.eqlIgnoreCase(name, "color")) return if (colorFn(args, p3)) |c| .{ .rgba = c } else null;
        return null;
    }
    if (named(s)) |v| return .{ .rgba = .{
        .r = @as(f32, @floatFromInt((v >> 16) & 255)) / 255.0,
        .g = @as(f32, @floatFromInt((v >> 8) & 255)) / 255.0,
        .b = @as(f32, @floatFromInt(v & 255)) / 255.0,
    } };
    return null;
}

fn indexOf(s: []const u8, c: u8) ?usize {
    for (s, 0..) |x, i| if (x == c) return i;
    return null;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn hex(s: []const u8) ?Rgba {
    var d: [8]u8 = undefined;
    if (s.len != 3 and s.len != 4 and s.len != 6 and s.len != 8) return null;
    for (s, 0..) |c, i| d[i] = hexDigit(c) orelse return null;
    var v: [4]u8 = .{ 0, 0, 0, 255 };
    if (s.len <= 4) {
        for (0..s.len) |i| v[i] = d[i] * 17;
    } else {
        for (0..s.len / 2) |i| v[i] = d[2 * i] * 16 + d[2 * i + 1];
    }
    return .{
        .r = @as(f32, @floatFromInt(v[0])) / 255.0,
        .g = @as(f32, @floatFromInt(v[1])) / 255.0,
        .b = @as(f32, @floatFromInt(v[2])) / 255.0,
        .a = @as(f32, @floatFromInt(v[3])) / 255.0,
    };
}

/// Up to 4 components (comma or space separated, '/' before alpha), each
/// a number and whether it was a percentage.
const Args = struct {
    v: [4]f32 = undefined,
    pct: [4]bool = .{ false, false, false, false },
    n: usize = 0,
};

fn args4(s: []const u8) ?Args {
    var a = Args{};
    var sc = parse.Scanner{ .s = s };
    sc.skipWs();
    while (!sc.eof()) {
        if (a.n == 4) return null;
        if (parse.startsWith(sc.s[sc.i..], "none")) {
            a.v[a.n] = 0;
            sc.i += 4;
        } else {
            a.v[a.n] = sc.number() orelse return null;
            if (sc.peek() == '%') {
                a.pct[a.n] = true;
                sc.i += 1;
            } else if (parse.startsWith(sc.s[sc.i..], "deg")) {
                sc.i += 3;
            }
        }
        a.n += 1;
        sc.skipWs();
        if (sc.peek() == ',' or sc.peek() == '/') sc.i += 1;
        sc.skipWs();
    }
    return a;
}

fn clamp01(v: f32) f32 {
    return @min(@max(v, 0), 1);
}

fn alphaOf(a: Args) f32 {
    if (a.n < 4) return 1;
    return clamp01(if (a.pct[3]) a.v[3] / 100 else a.v[3]);
}

fn rgbFn(s: []const u8) ?Rgba {
    const a = args4(s) orelse return null;
    if (a.n < 3) return null;
    var c: [3]f32 = undefined;
    for (0..3) |i| c[i] = clamp01(if (a.pct[i]) a.v[i] / 100 else a.v[i] / 255);
    return .{ .r = c[0], .g = c[1], .b = c[2], .a = alphaOf(a) };
}

fn hslFn(s: []const u8) ?Rgba {
    const a = args4(s) orelse return null;
    if (a.n < 3) return null;
    var h = a.v[0] / 360;
    h -= @floor(h);
    const sat = clamp01(a.v[1] / 100);
    const l = clamp01(a.v[2] / 100);
    const q = if (l < 0.5) l * (1 + sat) else l + sat - l * sat;
    const p = 2 * l - q;
    return .{ .r = hue(p, q, h + 1.0 / 3.0), .g = hue(p, q, h), .b = hue(p, q, h - 1.0 / 3.0), .a = alphaOf(a) };
}

fn hue(p: f32, q: f32, t_in: f32) f32 {
    var t = t_in;
    if (t < 0) t += 1;
    if (t > 1) t -= 1;
    if (t < 1.0 / 6.0) return p + (q - p) * 6 * t;
    if (t < 0.5) return q;
    if (t < 2.0 / 3.0) return p + (q - p) * (2.0 / 3.0 - t) * 6;
    return p;
}

fn colorFn(s_in: []const u8, p3: P3Mode) ?Rgba {
    const s = parse.trim(s_in);
    var i: usize = 0;
    while (i < s.len and !parse.isWs(s[i])) i += 1;
    const space = s[0..i];
    const a = args4(s[i..]) orelse return null;
    if (a.n < 3) return null;
    var c: [3]f32 = undefined;
    for (0..3) |k| c[k] = if (a.pct[k]) a.v[k] / 100 else a.v[k];
    const alpha = alphaOf(a);
    if (parse.eqlIgnoreCase(space, "srgb")) return .{ .r = clamp01(c[0]), .g = clamp01(c[1]), .b = clamp01(c[2]), .a = alpha };
    if (parse.eqlIgnoreCase(space, "srgb-linear")) return .{ .r = encode(c[0]), .g = encode(c[1]), .b = encode(c[2]), .a = alpha };
    if (parse.eqlIgnoreCase(space, "display-p3")) {
        switch (p3) {
            .ignore => return null,
            .as_srgb => return .{ .r = clamp01(c[0]), .g = clamp01(c[1]), .b = clamp01(c[2]), .a = alpha },
            .convert => {
                const r = decode(c[0]);
                const g = decode(c[1]);
                const b = decode(c[2]);
                // Linear Display P3 to linear sRGB (both D65).
                return .{
                    .r = encode(1.2249401 * r - 0.2249404 * g),
                    .g = encode(-0.0420569 * r + 1.0420571 * g),
                    .b = encode(-0.0196376 * r - 0.0786361 * g + 1.0982735 * b),
                    .a = alpha,
                };
            },
        }
    }
    return null;
}

fn powf(x: f32, y: f32) f32 {
    if (x <= 0) return 0;
    return @exp(y * @log(x));
}

/// The sRGB transfer function and its inverse (Display P3 uses the same).
pub fn decode(v: f32) f32 {
    const s = @abs(v);
    const l = if (s <= 0.04045) s / 12.92 else powf((s + 0.055) / 1.055, 2.4);
    return if (v < 0) -l else l;
}

pub fn encode(v_in: f32) f32 {
    const v = clamp01(v_in);
    return if (v <= 0.0031308) v * 12.92 else 1.055 * powf(v, 1.0 / 2.4) - 0.055;
}

fn named(s: []const u8) ?u32 {
    if (s.len > 20) return null;
    var buf: [20]u8 = undefined;
    for (s, 0..) |c, i| buf[i] = parse.lower(c);
    const k = buf[0..s.len];
    for (names) |n| if (parse.eql(n[0], k)) return n[1];
    return null;
}

const names = [_]struct { []const u8, u32 }{
    .{ "aliceblue", 0xf0f8ff },            .{ "antiquewhite", 0xfaebd7 },        .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },           .{ "azure", 0xf0ffff },               .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },               .{ "black", 0x000000 },               .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },                 .{ "blueviolet", 0x8a2be2 },          .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },            .{ "cadetblue", 0x5f9ea0 },           .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },            .{ "coral", 0xff7f50 },               .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },             .{ "crimson", 0xdc143c },             .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },             .{ "darkcyan", 0x008b8b },            .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },             .{ "darkgreen", 0x006400 },           .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },            .{ "darkmagenta", 0x8b008b },         .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },           .{ "darkorchid", 0x9932cc },          .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },           .{ "darkseagreen", 0x8fbc8f },        .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },        .{ "darkslategrey", 0x2f4f4f },       .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },           .{ "deeppink", 0xff1493 },            .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },             .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },            .{ "floralwhite", 0xfffaf0 },         .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },              .{ "gainsboro", 0xdcdcdc },           .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },                 .{ "goldenrod", 0xdaa520 },           .{ "gray", 0x808080 },
    .{ "green", 0x008000 },                .{ "greenyellow", 0xadff2f },         .{ "grey", 0x808080 },
    .{ "honeydew", 0xf0fff0 },             .{ "hotpink", 0xff69b4 },             .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },               .{ "ivory", 0xfffff0 },               .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },             .{ "lavenderblush", 0xfff0f5 },       .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },         .{ "lightblue", 0xadd8e6 },           .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },            .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },           .{ "lightgrey", 0xd3d3d3 },           .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },          .{ "lightseagreen", 0x20b2aa },       .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },      .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },          .{ "lime", 0x00ff00 },                .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },                .{ "magenta", 0xff00ff },             .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },     .{ "mediumblue", 0x0000cd },          .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },         .{ "mediumseagreen", 0x3cb371 },      .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a },    .{ "mediumturquoise", 0x48d1cc },     .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },         .{ "mintcream", 0xf5fffa },           .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },             .{ "navajowhite", 0xffdead },         .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },              .{ "olive", 0x808000 },               .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },               .{ "orangered", 0xff4500 },           .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },        .{ "palegreen", 0x98fb98 },           .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },        .{ "papayawhip", 0xffefd5 },          .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },                 .{ "pink", 0xffc0cb },                .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },           .{ "purple", 0x800080 },              .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },                  .{ "rosybrown", 0xbc8f8f },           .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },          .{ "salmon", 0xfa8072 },              .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },             .{ "seashell", 0xfff5ee },            .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },               .{ "skyblue", 0x87ceeb },             .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },            .{ "slategrey", 0x708090 },           .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },          .{ "steelblue", 0x4682b4 },           .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },                 .{ "thistle", 0xd8bfd8 },             .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },            .{ "violet", 0xee82ee },              .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },                .{ "whitesmoke", 0xf5f5f5 },          .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
};

const testing = @import("std").testing;

test "colour syntaxes" {
    const c = parseColor("#25D366", .convert).?.rgba;
    try testing.expectApproxEqAbs(@as(f32, 0x25) / 255.0, c.r, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0x66) / 255.0, c.b, 1e-6);
    try testing.expectEqual(@as(f32, 1), parseColor("#fff", .convert).?.rgba.g);
    try testing.expectApproxEqAbs(@as(f32, 0x88) / 255.0, parseColor("#0008", .convert).?.rgba.a, 1e-6);
    try testing.expectEqual(@as(f32, 1), parseColor("Red", .convert).?.rgba.r);
    try testing.expectEqual(Parsed.current, parseColor("currentcolor", .convert).?);
    const r = parseColor("rgb(100%, 50%, 0)", .convert).?.rgba;
    try testing.expectEqual(@as(f32, 0.5), r.g);
    const ra = parseColor("rgba(255 0 0 / 0.25)", .convert).?.rgba;
    try testing.expectEqual(@as(f32, 0.25), ra.a);
    const h = parseColor("hsl(120, 100%, 50%)", .convert).?.rgba;
    try testing.expectApproxEqAbs(@as(f32, 1), h.g, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), h.r, 1e-5);
    try testing.expectEqual(@as(?Parsed, null), parseColor("notacolor", .convert));
    // Display P3 white is sRGB white; P3 green is beyond sRGB (clipped).
    const w = parseColor("color(display-p3 1 1 1)", .convert).?.rgba;
    try testing.expectApproxEqAbs(@as(f32, 1), w.r, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), w.b, 1e-3);
    const g = parseColor("color(display-p3 0 1 0)", .convert).?.rgba;
    try testing.expectApproxEqAbs(@as(f32, 0), g.r, 1e-3);
    try testing.expectEqual(@as(?Parsed, null), parseColor("color(display-p3 0 1 0)", .ignore));
    try testing.expectApproxEqAbs(@as(f32, 0.5), parseColor("color(display-p3 0.5 0 0)", .as_srgb).?.rgba.r, 1e-6);
}
