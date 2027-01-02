//! Emoji that the app draws for the page. On a Mac only CoreText can read the
//! system's emoji font, and the process of a page may not use it; so the app
//! is asked for each emoji once and sends a small picture.
//!
//! In fonts it is one of the role `emoji` without bytes, and the number of
//! its glyph is a place in here. One table for all pages of the process.
const std = @import("std");
const js = @import("js");
const Lock = @import("sound.sig").Lock;

/// Pixels to a side of the pictures that come.
pub const side = 72;
pub const Whole = [side * side * 4]u8;
pub const Said = enum {
    drawn,
    /// The system has no one picture for these characters.
    none,
    /// No answer in time; the next one who needs it asks again.
    later,
};
/// Set by the process before the first page. `out`: red, green, blue and
/// alpha, not multiplied.
pub var ask: ?*const fn (words: []const u8, out: *Whole) Said = null;

/// How wide an emoji stands, and where its picture lies, in sizes of the
/// font: as the app's own texts have them (src/ui/kit/text.sig).
pub const wide = 1.25;
pub const left = 0.03 * wide;
pub const above = 0.8 * wide;
pub const tall = 0.94 * wide;

const longest = 16;
const kept = 512;
/// Each picture also in halves of its size, for small letters.
const sides = [_]u32{ 72, 36, 18, 9 };
const each = blk: {
    var n: usize = 0;
    for (sides) |s| n += s * s * 4;
    break :blk n;
};
const One = struct { n: u8 = 0, there: bool = false, cps: [longest]u32 = undefined };
var lock: Lock = .{};
var all: [kept]One = @splat(.{});
var n_all: usize = 0;
var pixels: js.heap.Region = .{};
var whole: Whole = undefined;

/// The place of an emoji; null: there is none, or no room.
pub fn find(cps: []const u32) ?u16 {
    const f = ask orelse return null;
    if (cps.len == 0 or cps.len > longest) return null;
    lock.take();
    defer lock.give();
    for (all[0..n_all], 0..) |*o, i| if (std.mem.eql(u32, o.cps[0..o.n], cps)) return if (o.there) @intCast(i) else null;
    if (n_all == kept) return null;
    if (pixels.size == 0) pixels = js.heap.Region.reserve(kept * each) catch return null;
    pixels.need((n_all + 1) * each) catch return null;
    var b: [longest * 4]u8 = undefined;
    var n: usize = 0;
    for (cps) |cp| n += std.unicode.utf8Encode(std.math.cast(u21, cp) orelse return null, b[n..]) catch return null;
    const said = f(b[0..n], &whole);
    if (said == .later) return null;
    const o = &all[n_all];
    o.n = @intCast(cps.len);
    @memcpy(o.cps[0..cps.len], cps);
    o.there = said == .drawn;
    if (o.there) keep(pixels.base[n_all * each ..][0..each]);
    n_all += 1;
    return if (o.there) @intCast(n_all - 1) else null;
}
/// Multiplied, so that halves are plain means.
fn keep(to: *[each]u8) void {
    var i: usize = 0;
    while (i < whole.len) : (i += 4) {
        const a: u32 = whole[i + 3];
        for (0..3) |k| to[i + k] = @intCast((whole[i + k] * a + 127) / 255);
        to[i + 3] = @intCast(a);
    }
    var from: usize = 0;
    for (sides[0 .. sides.len - 1], sides[1..]) |big, small| {
        const at = from + big * big * 4;
        for (0..small) |y| for (0..small) |x| for (0..4) |k| {
            const p = from + ((y * 2) * big + x * 2) * 4 + k;
            const sum = @as(u32, to[p]) + to[p + 4] + to[p + big * 4] + to[p + big * 4 + 4];
            to[at + (y * small + x) * 4 + k] = @intCast((sum + 2) / 4);
        };
        from = at;
    }
}
pub const Picture = struct { px: []const u8, side: u32 };
/// Its picture for about `px` pixels to a side: multiplied, never changed.
pub fn picture(i: u16, px: f32) ?Picture {
    // (who has the number got it after the picture was there)
    if (i >= kept or pixels.size == 0) return null;
    var at: usize = i * each;
    for (sides, 0..) |s, k| {
        if (k + 1 == sides.len or px > @as(f32, @floatFromInt(s)) * 0.6) return .{ .px = pixels.base[at..][0 .. s * s * 4], .side = s };
        at += s * s * 4;
    }
    unreachable;
}

test "emoji from outside" {
    const S = struct {
        var asked: u32 = 0;
        fn f(w: []const u8, out: *Whole) Said {
            asked += 1;
            if (std.mem.eql(u8, w, "a")) return .none;
            if (std.mem.eql(u8, w, "b")) return .later;
            for (0..side * side) |i| out[i * 4 ..][0..4].* = .{ 200, 100, 0, 128 };
            return .drawn;
        }
    };
    const was = .{ ask, n_all };
    ask = S.f;
    defer {
        ask = was[0];
        n_all = was[1];
    }
    const i = find(&.{ 0x1F44D, 0x1F3FD }).?;
    try std.testing.expectEqual(i, find(&.{ 0x1F44D, 0x1F3FD }).?);
    try std.testing.expect(find(&.{'a'}) == null and find(&.{'a'}) == null);
    try std.testing.expectEqual(2, S.asked);
    try std.testing.expect(find(&.{'b'}) == null and find(&.{'b'}) == null);
    try std.testing.expectEqual(4, S.asked);
    for ([_]f32{ 200, 30, 15, 3 }, sides) |px, s| {
        const p = picture(i, px).?;
        try std.testing.expectEqual(s, p.side);
        try std.testing.expectEqualSlices(u8, &.{ 100, 50, 0, 128 }, p.px[p.px.len - 4 ..]);
    }
}
