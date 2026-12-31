//! How the keys and values of what was read lie in memory: whole, in halves,
//! or rounded to 8 or 4 bits. The card and the processor hold them alike, so
//! that they can go to a file and back.
//!
//! For each layer: slot, keys then values, group. A group holds the rows of
//! all its places and then, when they are rounded, a scale (f16) for each 32
//! numbers. Rows are a multiple of 32 numbers long.
//!
//! A layer that sees only a window may have fewer places than the text: then
//! they are a ring, and place p of the text stands at p % places.
const std = @import("std");
const V = @import("rows.sig").V;
const rows = @import("rows.sig");

pub const Kind = enum(u32) { f16, q8, q4 };
/// Numbers with one scale.
pub const block = 32;

pub const Shape = struct {
    kind: Kind,
    /// Numbers of a row, and the places of a group.
    size: usize,
    places: usize,
    groups: usize,

    pub fn of(kind: Kind, head: usize, groups: usize, places: usize) Shape {
        return .{ .kind = kind, .size = std.mem.alignForward(usize, head, block), .places = places, .groups = groups };
    }
    pub fn rowBytes(s: Shape) usize {
        return switch (s.kind) {
            .f16 => 2 * s.size,
            .q8 => s.size,
            .q4 => s.size / 2,
        };
    }
    pub fn scaleBytes(s: Shape) usize {
        return if (s.kind == .f16) 0 else s.size / block * 2;
    }
    pub fn groupBytes(s: Shape) usize {
        return s.places * (s.rowBytes() + s.scaleBytes());
    }
    /// Of one layer for one slot.
    pub fn slotBytes(s: Shape) usize {
        return 2 * s.groups * s.groupBytes();
    }
    pub const Run = struct { at: usize, len: usize };
    /// The bytes of a group that hold the places from `from` to `end`, which
    /// are no more than it has: the rows and then the scales, each in two
    /// runs when the ring begins anew between them.
    pub fn runs(s: Shape, from: usize, end: usize) [4]Run {
        std.debug.assert(from <= end and end - from <= s.places);
        const start = s.spot(from);
        const first = @min(end - from, s.places - start);
        const rest = end - from - first;
        const line = s.rowBytes();
        const scale = s.scaleBytes();
        const scales = s.places * line;
        return .{ .{ .at = start * line, .len = first * line }, .{ .at = 0, .len = rest * line }, .{ .at = scales + start * scale, .len = first * scale }, .{ .at = scales, .len = rest * scale } };
    }
    /// Where a place of the text stands.
    pub inline fn spot(s: Shape, place: usize) usize {
        return if (place < s.places) place else place % s.places;
    }
};

/// A group in the processor's memory.
pub const Group = struct {
    shape: Shape,
    bytes: []align(2) u8,

    fn row(g: Group, place: usize) [*]align(2) u8 {
        return @alignCast(g.bytes[g.shape.spot(place) * g.shape.rowBytes() ..].ptr);
    }
    fn scales(g: Group, place: usize) [*]f16 {
        return @ptrCast(@alignCast(g.bytes[g.shape.places * g.shape.rowBytes() + g.shape.spot(place) * g.shape.scaleBytes() ..].ptr));
    }

    pub fn put(g: Group, place: usize, x: []const f32) void {
        const to = g.row(place);
        if (g.shape.kind == .f16) return rows.toHalves(x, @ptrCast(to));
        const scale = g.scales(place);
        for (0..g.shape.size / block) |b| {
            var numbers: [block]f32 = @splat(0);
            const from = x[@min(x.len, b * block)..@min(x.len, (b + 1) * block)];
            @memcpy(numbers[0..from.len], from);
            if (g.shape.kind == .q8) {
                var most: f32 = 0;
                for (numbers) |v| most = @max(most, @abs(v));
                scale[b] = @floatCast(most / 127);
                const by = if (scale[b] > 0) 1 / @as(f32, scale[b]) else 0;
                for (numbers, to[b * block ..][0..block]) |v, *o| o.* = @bitCast(@as(i8, @intFromFloat(std.math.clamp(@round(v * by), -127, 127))));
            } else {
                var most: f32 = 0;
                for (numbers) |v| if (@abs(v) > @abs(most)) {
                    most = v;
                };
                scale[b] = @floatCast(most / -8);
                const by = if (scale[b] != 0) 1 / @as(f32, scale[b]) else 0;
                for (to[b * block / 2 ..][0 .. block / 2], 0..) |*o, i| {
                    var pair: [2]u8 = undefined;
                    for (&pair, numbers[2 * i ..][0..2]) |*p, v| p.* = @intFromFloat(std.math.clamp(@floor(v * by + 8.5), 0, 15));
                    o.* = pair[0] | (pair[1] << 4);
                }
            }
        }
    }

    inline fn open(comptime kind: Kind, from: [*]const u8) [block / 8]V {
        var out: [block / 8]V = undefined;
        if (kind == .q8) {
            inline for (&out, 0..) |*o, i| o.* = @floatFromInt(@as(@Vector(8, i8), @bitCast(from[i * 8 ..][0..8].*)));
        } else {
            const pairs: @Vector(16, u8) = from[0..16].*;
            const low = pairs & @as(@Vector(16, u8), @splat(15));
            const high = pairs >> @splat(4);
            const all: [2][16]u8 = .{
                @shuffle(u8, low, high, @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 }),
                @shuffle(u8, low, high, @Vector(16, i32){ 8, -9, 9, -10, 10, -11, 11, -12, 12, -13, 13, -14, 14, -15, 15, -16 }),
            };
            inline for (&out, 0..) |*o, i| o.* = @as(V, @floatFromInt(@as(@Vector(8, u8), all[i / 2][(i % 2) * 8 ..][0..8].*))) - @as(V, @splat(8));
        }
        return out;
    }
    /// A kept row with `y`, whose length is that of a head.
    pub fn dot(g: Group, place: usize, y: []const f32) f32 {
        const from = g.row(place);
        switch (g.shape.kind) {
            .f16 => return rows.dotHalf(@as([*]const f16, @ptrCast(from))[0..y.len], y.ptr),
            inline else => |kind| {
                const scale = g.scales(place);
                var sum: f32 = 0;
                var b: usize = 0;
                while (b * block < y.len) : (b += 1) {
                    const x = open(kind, from + b * g.shape.rowBytes() / (g.shape.size / block));
                    var part: V = @splat(0);
                    inline for (x, 0..) |v, i| part = @mulAdd(V, v, eightOf(y, b * block + i * 8), part);
                    sum += @reduce(.Add, part) * scale[b];
                }
                return sum;
            },
        }
    }
    inline fn eightOf(y: []const f32, at: usize) V {
        if (at + 8 <= y.len) return y[at..][0..8].*;
        var out: [8]f32 = @splat(0);
        if (at < y.len) @memcpy(out[0 .. y.len - at], y[at..]);
        return out;
    }
    /// to += share * a kept row
    pub fn add(g: Group, place: usize, to: []f32, share: f32) void {
        const from = g.row(place);
        switch (g.shape.kind) {
            .f16 => rows.addHalf(to, @ptrCast(from), share),
            inline else => |kind| {
                const scale = g.scales(place);
                var b: usize = 0;
                while (b * block < to.len) : (b += 1) {
                    const x = open(kind, from + b * g.shape.rowBytes() / (g.shape.size / block));
                    const by: V = @splat(share * scale[b]);
                    inline for (x, 0..) |v, i| {
                        const at = b * block + i * 8;
                        if (at + 8 <= to.len) {
                            to[at..][0..8].* = @mulAdd(V, v, by, to[at..][0..8].*);
                        } else if (at < to.len) {
                            const all: [8]f32 = v * by;
                            for (to[at..], all[0 .. to.len - at]) |*o, a| o.* += a;
                        }
                    }
                }
            },
        }
    }
};
