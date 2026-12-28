//! Colours as CSS writes them: names, #rgb, #rgba, #rrggbb, #rrggbbaa,
//! rgb(), rgba(), hsl() and hsla().
const std = @import("std");

pub const Rgba = struct {
    rgb: u24,
    a: f32 = 1,

    /// Light or dark: which text can be read on it.
    pub fn light(c: Rgba) bool {
        const r: f32 = @floatFromInt(c.rgb >> 16);
        const g: f32 = @floatFromInt((c.rgb >> 8) & 0xFF);
        const b: f32 = @floatFromInt(c.rgb & 0xFF);
        return 0.299 * r + 0.587 * g + 0.114 * b > 140;
    }
};

/// Null: not a colour that is known here.
pub fn parse(text: []const u8) ?Rgba {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0) return null;
    if (s[0] == '#') {
        const h = s[1..];
        var d: [8]u8 = undefined;
        if (h.len != 3 and h.len != 4 and h.len != 6 and h.len != 8) return null;
        for (h, 0..) |c, i| d[i] = std.fmt.charToDigit(c, 16) catch return null;
        var v: [4]u8 = .{ 0, 0, 0, 255 };
        const short = h.len < 6;
        for (0..if (short) h.len else h.len / 2) |i| v[i] = if (short) d[i] * 17 else d[2 * i] * 16 + d[2 * i + 1];
        return of(v[0], v[1], v[2], @as(f32, @floatFromInt(v[3])) / 255);
    }
    if (std.mem.findScalar(u8, s, '(')) |at| {
        if (s[s.len - 1] != ')') return null;
        const hsl = std.ascii.startsWithIgnoreCase(s, "hsl");
        if (!hsl and !std.ascii.startsWithIgnoreCase(s, "rgb")) return null;
        var v: [4]f32 = .{ 0, 0, 0, 1 };
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, s[at + 1 .. s.len - 1], " ,/\t\r\n");
        while (it.next()) |raw| : (n += 1) {
            if (n == 4) return null;
            const percent = raw[raw.len - 1] == '%';
            const word = if (percent) raw[0 .. raw.len - 1] else if (std.mem.endsWith(u8, raw, "deg")) raw[0 .. raw.len - 3] else raw;
            const x = std.fmt.parseFloat(f32, word) catch return null;
            if (!std.math.isFinite(x)) return null;
            v[n] = if (!percent) x else if (n == 3 or hsl) x / 100 else x * 2.55;
        }
        if (n < 3) return null;
        const a = std.math.clamp(v[3], 0, 1);
        if (!hsl) return of(byte(v[0]), byte(v[1]), byte(v[2]), a);
        const h = @mod(v[0], 360) / 30;
        const l = std.math.clamp(v[2], 0, 1);
        const c = std.math.clamp(v[1], 0, 1) * @min(l, 1 - l);
        var out: [3]u8 = undefined;
        for (&out, [3]f32{ 0, 8, 4 }) |*o, k| {
            const m = @mod(k + h, 12);
            o.* = byte(255 * (l - c * @max(-1, @min(@min(m - 3, 9 - m), 1))));
        }
        return of(out[0], out[1], out[2], a);
    }
    if (std.ascii.eqlIgnoreCase(s, "transparent")) return .{ .rgb = 0, .a = 0 };
    if (s.len > 24) return null;
    var low: [24]u8 = undefined;
    return .{ .rgb = names.get(loweredInto(&low, s)) orelse return null };
}

fn byte(x: f32) u8 {
    return @intFromFloat(std.math.clamp(x, 0, 255) + 0.499);
}
fn of(r: u8, g: u8, b: u8, a: f32) Rgba {
    return .{ .rgb = (@as(u24, r) << 16) | (@as(u24, g) << 8) | b, .a = a };
}

const names = std.StaticStringMap(u24).initComptime(.{
    .{ "aliceblue", 0xf0f8ff }, .{ "antiquewhite", 0xfaebd7 }, .{ "aqua", 0x00ffff }, .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff }, .{ "beige", 0xf5f5dc }, .{ "bisque", 0xffe4c4 }, .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd }, .{ "blue", 0x0000ff }, .{ "blueviolet", 0x8a2be2 }, .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 }, .{ "cadetblue", 0x5f9ea0 }, .{ "chartreuse", 0x7fff00 }, .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 }, .{ "cornflowerblue", 0x6495ed }, .{ "cornsilk", 0xfff8dc }, .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff }, .{ "darkblue", 0x00008b }, .{ "darkcyan", 0x008b8b }, .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 }, .{ "darkgreen", 0x006400 }, .{ "darkgrey", 0xa9a9a9 }, .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b }, .{ "darkolivegreen", 0x556b2f }, .{ "darkorange", 0xff8c00 }, .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 }, .{ "darksalmon", 0xe9967a }, .{ "darkseagreen", 0x8fbc8f }, .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f }, .{ "darkslategrey", 0x2f4f4f }, .{ "darkturquoise", 0x00ced1 }, .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 }, .{ "deepskyblue", 0x00bfff }, .{ "dimgray", 0x696969 }, .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff }, .{ "firebrick", 0xb22222 }, .{ "floralwhite", 0xfffaf0 }, .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff }, .{ "gainsboro", 0xdcdcdc }, .{ "ghostwhite", 0xf8f8ff }, .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 }, .{ "gray", 0x808080 }, .{ "green", 0x008000 }, .{ "greenyellow", 0xadff2f },
    .{ "grey", 0x808080 }, .{ "honeydew", 0xf0fff0 }, .{ "hotpink", 0xff69b4 }, .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 }, .{ "ivory", 0xfffff0 }, .{ "khaki", 0xf0e68c }, .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 }, .{ "lawngreen", 0x7cfc00 }, .{ "lemonchiffon", 0xfffacd }, .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 }, .{ "lightcyan", 0xe0ffff }, .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 }, .{ "lightgrey", 0xd3d3d3 }, .{ "lightpink", 0xffb6c1 }, .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa }, .{ "lightskyblue", 0x87cefa }, .{ "lightslategray", 0x778899 }, .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de }, .{ "lightyellow", 0xffffe0 }, .{ "lime", 0x00ff00 }, .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 }, .{ "magenta", 0xff00ff }, .{ "maroon", 0x800000 }, .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd }, .{ "mediumorchid", 0xba55d3 }, .{ "mediumpurple", 0x9370db }, .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee }, .{ "mediumspringgreen", 0x00fa9a }, .{ "mediumturquoise", 0x48d1cc }, .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 }, .{ "mintcream", 0xf5fffa }, .{ "mistyrose", 0xffe4e1 }, .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead }, .{ "navy", 0x000080 }, .{ "oldlace", 0xfdf5e6 }, .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 }, .{ "orange", 0xffa500 }, .{ "orangered", 0xff4500 }, .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa }, .{ "palegreen", 0x98fb98 }, .{ "paleturquoise", 0xafeeee }, .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 }, .{ "peachpuff", 0xffdab9 }, .{ "peru", 0xcd853f }, .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd }, .{ "powderblue", 0xb0e0e6 }, .{ "purple", 0x800080 }, .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 }, .{ "rosybrown", 0xbc8f8f }, .{ "royalblue", 0x4169e1 }, .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 }, .{ "sandybrown", 0xf4a460 }, .{ "seagreen", 0x2e8b57 }, .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d }, .{ "silver", 0xc0c0c0 }, .{ "skyblue", 0x87ceeb }, .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 }, .{ "slategrey", 0x708090 }, .{ "snow", 0xfffafa }, .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 }, .{ "tan", 0xd2b48c }, .{ "teal", 0x008080 }, .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 }, .{ "turquoise", 0x40e0d0 }, .{ "violet", 0xee82ee }, .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff }, .{ "whitesmoke", 0xf5f5f5 }, .{ "yellow", 0xffff00 }, .{ "yellowgreen", 0x9acd32 },
});

test "colours" {
    const t = std.testing;
    try t.expectEqual(@as(u24, 0xFF0000), parse("red").?.rgb);
    try t.expectEqual(@as(u24, 0xAABBCC), parse("#abc").?.rgb);
    try t.expectEqual(@as(u24, 0x102030), parse(" #102030 ").?.rgb);
    try t.expectApproxEqAbs(@as(f32, 0.5), parse("#10203080").?.a, 0.01);
    try t.expectEqual(@as(u24, 0x0A141E), parse("rgb(10, 20, 30)").?.rgb);
    try t.expectEqual(@as(u24, 0x00FF00), parse("hsl(120, 100%, 50%)").?.rgb);
    try t.expectEqual(@as(f32, 0), parse("transparent").?.a);
    for ([_][]const u8{ "", "#", "#12", "#ggg", "rgb(", "rgb()", "rgb(1,2)", "rgb(1,2,3,4,5)", "url(#a)", "nocolour", "rgb(nan,1,1)" }) |bad| try t.expect(parse(bad) == null);
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
