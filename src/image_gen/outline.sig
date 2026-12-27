//! What a control picture is made of when a photograph is given: its edges
//! (after Canny), the dark lines of a drawing, or its light without colour.
//! White on black, as the control model was taught. No model is needed.
const std = @import("std");

pub const Kind = enum { as_it_is, edges, drawing, grey };

/// Numbers of work for `pixels` pixels.
pub fn workValues(pixels: usize) usize {
    return pixels * 3;
}

/// rgb[high][wide][3], changed in place.
pub fn make(kind: Kind, rgb: []u8, wide: usize, work: []f32) void {
    const count = rgb.len / 3;
    if (kind == .as_it_is or count == 0) return;
    const a = work[0..count];
    const b = work[count..][0..count];
    const c = work[2 * count ..][0..count];
    for (a, 0..) |*y, i| y.* = 0.299 * @as(f32, @floatFromInt(rgb[i * 3])) + 0.587 * @as(f32, @floatFromInt(rgb[i * 3 + 1])) + 0.114 * @as(f32, @floatFromInt(rgb[i * 3 + 2]));
    switch (kind) {
        .as_it_is => unreachable,
        .grey => {},
        .drawing => {
            // Darker than what is around it.
            @memcpy(b, a);
            blur(a, c, wide, 0.8);
            blur(b, c, wide, @max(3, @as(f32, @floatFromInt(@max(wide, count / wide))) / 200));
            for (a, b) |*x, around| x.* = std.math.clamp((around - x.* - 8) * 4, 0, 255);
        },
        .edges => edges(a, b, c, wide),
    }
    for (a, 0..) |y, i| @memset(rgb[i * 3 ..][0..3], @intFromFloat(@round(std.math.clamp(y, 0, 255))));
}

/// The same looked for in 3/8 of the size, so that its lines are few and
/// broad: some control models were taught with such. Both sides are multiples
/// of 8.
pub fn makeBroad(kind: Kind, rgb: []u8, wide: usize, work: []f32) void {
    if (kind == .as_it_is or rgb.len == 0) return;
    const high = rgb.len / 3 / wide;
    const w = wide / 8 * 3;
    const h = high / 8 * 3;
    // In thirds of a pixel: one of the small ones covers eight. It never lies
    // behind what is still to be read.
    for (0..h) |y| for (0..w) |x| {
        var sums: [3]usize = @splat(0);
        for (y * 8 / 3..(y * 8 + 7) / 3 + 1) |v| for (x * 8 / 3..(x * 8 + 7) / 3 + 1) |u| {
            const by = shared(y, v) * shared(x, u);
            for (&sums, rgb[(v * wide + u) * 3 ..][0..3]) |*sum, one| sum.* += by * one;
        };
        for (rgb[(y * w + x) * 3 ..][0..3], sums) |*to, sum| to.* = @intCast((sum + 32) / 64);
    };
    make(kind, rgb[0 .. w * h * 3], w, work);
    const small = work[0 .. w * h];
    for (small, 0..) |*to, i| to.* = @floatFromInt(rgb[i * 3]);
    for (0..high) |y| for (0..wide) |x| {
        const v = between(y, h);
        const u = between(x, w);
        const above = small[v.a * w + u.a] * (1 - u.by) + small[v.a * w + u.b] * u.by;
        const below = small[v.b * w + u.a] * (1 - u.by) + small[v.b * w + u.b] * u.by;
        @memset(rgb[(y * wide + x) * 3 ..][0..3], @intFromFloat(@round(above * (1 - v.by) + below * v.by)));
    };
}
/// How many thirds of pixel `large` lie in the small pixel.
fn shared(little: usize, large: usize) usize {
    return @min(little * 8 + 8, large * 3 + 3) - @max(little * 8, large * 3);
}
fn between(at: usize, count: usize) struct { a: usize, b: usize, by: f32 } {
    const x = @max(0, (@as(f32, @floatFromInt(at)) + 0.5) * 0.375 - 0.5);
    const a: usize = @intFromFloat(x);
    return .{ .a = a, .b = @min(count - 1, a + 1), .by = x - @floor(x) };
}

/// Gauss in two passes; the border goes on outside.
fn blur(x: []f32, room: []f32, wide: usize, sigma: f32) void {
    var bell: [97]f32 = undefined;
    const reach: usize = @min((bell.len - 1) / 2, @as(usize, @intFromFloat(@ceil(sigma * 3))));
    var sum: f32 = 0;
    const own = bell[0 .. 2 * reach + 1];
    for (own, 0..) |*w, i| {
        const d = @as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(reach));
        w.* = @exp(-d * d / (2 * sigma * sigma));
        sum += w.*;
    }
    for (own) |*w| w.* /= sum;
    const high = x.len / wide;
    for (0..high) |y| for (0..wide) |u| {
        var v: f32 = 0;
        for (own, 0..) |w, i| v += w * x[y * wide + @min(wide - 1, (u + i) -| reach)];
        room[y * wide + u] = v;
    };
    @memset(x, 0);
    for (0..high) |y| for (own, 0..) |w, i| {
        const from = room[@min(high - 1, (y + i) -| reach) * wide ..][0..wide];
        for (x[y * wide ..][0..wide], from) |*to, v| to.* += w * v;
    };
}

/// grey becomes 0 or 255.
fn edges(grey: []f32, slope: []f32, way: []f32, wide: usize) void {
    const high = grey.len / wide;
    blur(grey, slope, wide, 1.2);
    var counts: [1024]usize = @splat(0);
    for (0..high) |y| for (0..wide) |x| {
        const l = x -| 1;
        const r = @min(wide - 1, x + 1);
        const up = grey[(y -| 1) * wide ..][0..wide];
        const here = grey[y * wide ..][0..wide];
        const down = grey[@min(high - 1, y + 1) * wide ..][0..wide];
        const dx = up[r] + 2 * here[r] + down[r] - up[l] - 2 * here[l] - down[l];
        const dy = down[l] + 2 * down[x] + down[r] - up[l] - 2 * up[x] - up[r];
        const s = @abs(dx) + @abs(dy);
        slope[y * wide + x] = s;
        counts[@min(counts.len - 1, @as(usize, @intFromFloat(s)))] += 1;
        // Which neighbours lie across the edge: beside, falling, above, rising.
        const flat = @abs(dy) < 0.4142 * @abs(dx);
        const steep = @abs(dx) < 0.4142 * @abs(dy);
        way[y * wide + x] = if (flat) 0 else if (steep) 2 else if (dx * dy > 0) 1 else 3;
    };
    // A dull picture has edges, too: the steepest tenth counts.
    var seen: usize = 0;
    const sure: f32 = @floatFromInt(for (counts, 0..) |n, i| {
        seen += n;
        if (seen * 10 >= grey.len * 9) break std.math.clamp(i, 40, 200);
    } else 200);
    const maybe = sure / 2;
    // grey: 0 no, 1 perhaps, 255 yes; `way` is then the list of those to follow.
    for (0..high) |y| for (0..wide) |x| {
        const i = y * wide + x;
        const s = slope[i];
        grey[i] = 0;
        if (s < maybe or x == 0 or y == 0 or x + 1 == wide or y + 1 == high) continue;
        const step: usize = switch (@as(u2, @intFromFloat(way[i]))) {
            0 => 1,
            1 => wide + 1,
            2 => wide,
            3 => wide - 1,
        };
        if (s > slope[i - step] and s >= slope[i + step]) grey[i] = 1;
    };
    const list: []u32 = @ptrCast(way);
    for (0..grey.len) |start| {
        if (grey[start] != 1 or slope[start] < sure) continue;
        var n: usize = 1;
        list[0] = @intCast(start);
        grey[start] = 255;
        while (n != 0) {
            n -= 1;
            const i = list[n];
            for ([_]usize{ i - wide - 1, i - wide, i - wide + 1, i - 1, i + 1, i + wide - 1, i + wide, i + wide + 1 }) |k| if (grey[k] == 1) {
                grey[k] = 255;
                list[n] = @intCast(k);
                n += 1;
            };
        }
    }
    for (grey) |*x| if (x.* == 1) {
        x.* = 0;
    };
}

test "a square has four edges, a line is found" {
    const side = 64;
    var rgb: [side * side * 3]u8 = undefined;
    var work: [workValues(side * side)]f32 = undefined;
    for (0..side) |y| for (0..side) |x| {
        const in = x >= 16 and x < 48 and y >= 16 and y < 48;
        rgb[(y * side + x) * 3 ..][0..3].* = @splat(if (in) 200 else 30);
    };
    make(.edges, &rgb, side, &work);
    var on: usize = 0;
    for (0..side) |y| for (0..side) |x| {
        if (rgb[(y * side + x) * 3] == 0) continue;
        on += 1;
        const near = struct {
            fn at(v: usize) bool {
                return (v >= 14 and v <= 17) or (v >= 46 and v <= 49);
            }
        }.at;
        try std.testing.expect(near(x) or near(y));
    };
    try std.testing.expect(on > 100 and on < 160);
    // The same from afar: broader, and just as near to where it is.
    for (0..side) |y| for (0..side) |x| {
        const in = x >= 16 and x < 48 and y >= 16 and y < 48;
        rgb[(y * side + x) * 3 ..][0..3].* = @splat(if (in) 200 else 30);
    };
    makeBroad(.edges, &rgb, side, &work);
    on = 0;
    for (0..side) |y| for (0..side) |x| {
        if (rgb[(y * side + x) * 3] < 128) continue;
        on += 1;
        const near = struct {
            fn at(v: usize) bool {
                return (v >= 11 and v <= 20) or (v >= 43 and v <= 52);
            }
        }.at;
        try std.testing.expect(near(x) or near(y));
    };
    try std.testing.expect(on > 200 and on < 700);
    // A thin dark line on paper becomes white on black.
    @memset(&rgb, 240);
    for (0..side) |x| rgb[(30 * side + x) * 3 ..][0..3].* = @splat(20);
    make(.drawing, &rgb, side, &work);
    try std.testing.expect(rgb[(30 * side + 30) * 3] > 200 and rgb[(10 * side + 30) * 3] == 0);
}
