//! picture_prepare.sig for clips: some pictures out of each film, cut to a
//! size of its shape, as latents over time, and the captions. The files lie
//! beside each other in the same way.
const std = @import("std");
const bicubic = @import("resize_bicubic");
const reel = @import("video_gen").reel;
const Sha256 = @import("sha256").Sha256;
const files = @import("files.sig");
const picture_prepare = @import("picture_prepare.sig");
const picture_rows = @import("picture_rows.sig");
const Memory = @import("memory.sig").Memory;
const Key = picture_prepare.Key;
const Watch = picture_prepare.Watch;

pub const least_frames = 5;
pub const most_frames = 81;
pub const most_pieces = 16;

pub const How = struct {
    base: picture_prepare.How,
    /// Pictures of a piece: one more than a multiple of four.
    frames: usize = 17,
    /// Pictures of a second.
    speed: usize = 24,
    /// So many pieces, one after the other, are taken out of a long film.
    pieces: usize = 1,
};
/// So many of `count` pictures can be used.
pub fn usable(count: usize) usize {
    return if (count == 0) 0 else (count - 1) / 4 * 4 + 1;
}
/// Frames of the latents.
pub fn deep(frames: usize) usize {
    return 1 + (frames - 1) / 4;
}

/// `Coder` is picture_prepare.sig's, with instead of `picture`
///
///     clip(rgb [frame][high][wide][3], frames, high, wide, out)
pub const Prepared = struct {
    /// Its pictures are the pieces.
    base: picture_prepare.Prepared = .{},
    /// Frames of the latents of each piece.
    frames: []u8 = &.{},
    /// Pieces that hold fewer pictures than was asked for.
    short: usize = 0,

    pub fn make(p: *Prepared, memory: *Memory, coder: anytype, rows: []const picture_rows.Row, how: *const How, watch: Watch) !void {
        p.* = .{ .base = .{
            .store = .{ .folder = how.base.folder },
            .how = how.base,
            .sizes = picture_rows.Sizes.on(how.base.side, how.base.shapes, 2 * coder.factor) orelse return error.NoSuchSize,
            .channels = coder.channels,
            .factor = coder.factor,
            .word_width = coder.word_width,
        } };
        const b = &p.base;
        if (!files.exists(how.base.folder) and !files.makeFolder(how.base.folder)) return error.FolderProblem;
        const most = rows.len * how.pieces;
        b.pictures = try memory.take(picture_prepare.Prepared.Picture, most);
        b.size_of = try memory.take(u8, most);
        p.frames = try memory.take(u8, most);
        const said = try memory.take([]const u8, most);
        var n: usize = 0;
        for (rows, 0..) |*row, i| {
            if (watch.step(watch.context, .pictures, i, rows.len)) return error.Stopped;
            const count = p.one(coder, row.path, how, n) catch |e| {
                const why: []const u8 = switch (e) {
                    error.FileMissing => "the file is not there",
                    error.FileUnreadable => "the disk cannot read it",
                    error.Unreadable => "it is no film that this Windows can read",
                    error.TooShort => "it is shorter than five pictures",
                    else => return e,
                };
                b.found.bad += 1;
                if (b.found.why.len == 0) {
                    b.found.why = why;
                    b.found.first_bad = row.path;
                }
                continue;
            };
            for (n..n + count) |k| {
                b.pictures[k].row = @intCast(i);
                said[k] = row.caption;
            }
            n += count;
        }
        _ = watch.step(watch.context, .pictures, rows.len, rows.len);
        if (n == 0) return error.NoRows;
        b.pictures = b.pictures[0..n];
        b.size_of = b.size_of[0..n];
        p.frames = p.frames[0..n];
        return b.captions(memory, coder, said, watch);
    }

    /// The pieces of a film, from number `first` on; how many.
    fn one(p: *Prepared, coder: anytype, path: []const u8, how: *const How, first: usize) !usize {
        const b = &p.base;
        const digest = blk: {
            var map = try files.Map.open(path);
            defer map.close();
            var h: Sha256 = .init();
            h.update(map.bytes);
            break :blk h.final();
        };
        var film: reel.Reel = .{};
        try film.open(path);
        defer film.close();
        const size = b.sizes.nearest(film.width(), film.height());
        const to = b.sizes.list[size];
        const cut: picture_rows.Cut = .of(film.width(), film.height(), to);
        var work: Memory = .{};
        defer work.close();
        const Rooms = struct { pixels: []u8, latents: []f32, halves: []f16 };
        var made: ?Rooms = null;
        const frame = to.pixels() * 3;
        const numbers = to.high / b.factor * (to.wide / b.factor) * b.channels;
        for (0..how.pieces) |piece| {
            const at = first + piece;
            var out: picture_prepare.Prepared.Picture = .{ .latents = undefined, .mirrored = undefined, .words = 0, .size = @intCast(size), .row = 0 };
            const parts = [_]u64{ coder.marks[0], to.wide, to.high, how.frames, how.speed, piece };
            out.latents = picture_prepare.keyOf("clip", &parts, &digest);
            out.mirrored = picture_prepare.keyOf("mirrored-clip", &parts, &digest);
            const both = [_]*const Key{ &out.latents, &out.mirrored };
            const wanted = both[0..if (b.how.mirror) 2 else 1];
            var there: [2]usize = @splat(0);
            for (wanted, there[0..wanted.len]) |key, *t| t.* = try p.known(key, to);
            var count: usize = if (wanted.len == 1) there[0] else if (there[0] == there[1]) there[0] else 0;
            if (count == 0) {
                if (made == null) made = .{
                    .pixels = try work.take(u8, how.frames * frame),
                    .latents = try work.take(f32, deep(how.frames) * numbers),
                    .halves = try work.take(f16, deep(how.frames) * numbers),
                };
                const room = &made.?;
                const pictures = try cutOut(&film, &cut, to, how, piece, room.pixels);
                // What is left of a film is no piece of its own.
                if (pictures < if (piece == 0) @as(usize, least_frames) else how.frames) {
                    if (piece == 0) return error.TooShort;
                    return piece;
                }
                count = deep(pictures);
                for (wanted, 0..) |key, turned| {
                    if (turned == 1) mirror(room.pixels[0 .. pictures * frame], to.wide);
                    const own = room.latents[0 .. count * numbers];
                    try coder.clip(room.pixels[0 .. pictures * frame], pictures, to.high, to.wide, own);
                    for (room.halves[0..own.len], own) |*o, v| {
                        o.* = @floatCast(v);
                        // The model that made them is broken, not this film.
                        if (!std.math.isFinite(o.*)) return error.NoNumber;
                    }
                    try b.store.write(key, .latents, .{ @intCast(count * (to.high / b.factor)), @intCast(to.wide / b.factor), @intCast(b.channels) }, std.mem.sliceAsBytes(room.halves[0..own.len]));
                    b.found.made += 1;
                }
            }
            b.pictures[at] = out;
            b.size_of[at] = @intCast(size);
            p.frames[at] = @intCast(count);
            p.short += @intFromBool(count < deep(how.frames));
            if (piece == 0) b.found.small += @intFromBool(cut.small);
        }
        return how.pieces;
    }
    /// Frames of what is on the disk under this name; 0: nothing that fits.
    fn known(p: *const Prepared, key: *const Key, to: picture_rows.Size) !usize {
        const b = &p.base;
        const is = try b.store.shapeOf(key, .latents) orelse return 0;
        const high = to.high / b.factor;
        if (is[0] == 0 or is[0] % high != 0 or is[1] != to.wide / b.factor or is[2] != b.channels or is[0] / high > deep(most_frames)) return 0;
        return is[0] / high;
    }
    /// The pictures of a piece, as many as there are and can be used.
    fn cutOut(film: *reel.Reel, cut: *const picture_rows.Cut, to: picture_rows.Size, how: *const How, piece: usize, out: []u8) !usize {
        const wide = film.width();
        const high = film.height();
        var work: Memory = .{};
        defer work.close();
        const rgb = try work.take(u8, wide * high * 3);
        const room = try work.take(u8, bicubic.workBytes(cut.wide, cut.high, to.wide, to.high));
        const frame = to.pixels() * 3;
        for (0..how.frames) |i| {
            const when = (piece * how.frames + i) * reel.second / how.speed;
            if (!try film.seek(@intCast(when))) return usable(i);
            // It may change its size on the way; then the piece ends.
            if (film.width() != wide or film.height() != high) return usable(i);
            try film.rgb(rgb);
            try bicubic.resize(cut.take(rgb, wide), cut.wide, cut.high, out[i * frame ..][0..frame], to.wide, to.high, @alignCast(room));
        }
        return how.frames;
    }
    fn mirror(rgb: []u8, wide: usize) void {
        var line: usize = 0;
        while (line < rgb.len) : (line += wide * 3) for (0..wide / 2) |x| {
            std.mem.swap([3]u8, rgb[line + x * 3 ..][0..3], rgb[line + (wide - 1 - x) * 3 ..][0..3]);
        };
    }
};

test "pictures that can be used, and a mirror" {
    const t = std.testing;
    try t.expect(usable(0) == 0 and usable(4) == 1 and usable(5) == 5 and usable(16) == 13 and usable(17) == 17);
    try t.expect(deep(1) == 1 and deep(17) == 5 and deep(81) == 21);
    var rgb = [_]u8{ 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 5, 6, 6, 6 };
    Prepared.mirror(&rgb, 3);
    try t.expectEqualSlices(u8, &.{ 3, 3, 3, 2, 2, 2, 1, 1, 1, 6, 6, 6, 5, 5, 5, 4, 4, 4 }, &rgb);
}
