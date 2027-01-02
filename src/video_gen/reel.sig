//! A film's pictures one after the other, by the decoders that Windows has
//! (Media Foundation): MP4 and MOV, and AVI, MKV and WebM as far as this
//! Windows knows what is in them.
//!
//! The places in the tables are those of mfreadwrite.h and mfobjects.h. On
//! macOS the same names are reel_mac.sig.
const std = @import("std");
const on_mac = @import("builtin").os.tag == .macos;
const movie = @import("movie.sig");
const Guid = movie.Guid;
const Object = movie.Object;

pub const Error = error{
    /// This Windows cannot decode films at all.
    NoReader,
    /// No film, one of a kind that Windows does not know, or a damaged one.
    Unreadable,
};
pub const max_side = 8192;
/// A second, in the units of Media Foundation.
pub const second = 10_000_000;

const first_video: u32 = 0xffff_fffc;
const every: u32 = 0xffff_fffe;
const rgb32: Guid = .of("00000016-0000-0010-8000-00aa00389b71");
/// Lets the reader change colours by itself.
const change: Guid = .of("fb394f3d-ccf1-42ee-bbb3-f9b845d5681d");
const stride_key: Guid = .of("644b4e48-1e02-4516-b0eb-c01ca9d49ac6");
const turn_key: Guid = .of("c380465d-2271-428c-9b83-ecea3b4a85c1");
/// IMF2DBuffer
const flat: Guid = .of("7dc9d5f9-9ed9-44ec-9bbf-0600bb589fbb");

pub const Reel = if (on_mac) @import("reel_mac.sig").Reel else struct {
    reader: ?*Object = null,
    /// Of the file's pictures; they may have to be turned.
    w: u32 = 0,
    h: u32 = 0,
    /// Bytes from one line to the next; below zero: the last line is first.
    stride: i32 = 0,
    /// Degrees to the right.
    turn: u32 = 0,
    /// The picture that is seen now and the one after it, and when each begins.
    now: ?*Object = null,
    now_at: i64 = 0,
    after: ?*Object = null,
    after_at: i64 = 0,
    first_at: ?i64 = null,
    /// How long the last picture was seen.
    long: i64 = second / 24,
    over: bool = false,

    pub fn open(r: *Reel, path: []const u8) Error!void {
        r.* = .{};
        const f = movie.Foundation.get() catch return error.NoReader;
        var name: [4096:0]u16 = undefined;
        const n = std.unicode.calcWtf16LeLen(path) catch return error.Unreadable;
        if (n >= name.len) return error.Unreadable;
        _ = std.unicode.wtf8ToWtf16Le(&name, path) catch return error.Unreadable;
        name[n] = 0;
        // Media Foundation takes no name with slashes the other way round.
        for (name[0..n]) |*c| if (c.* == '/') {
            c.* = '\\';
        };
        var wishes: ?*Object = null;
        if (f.MFCreateAttributes(&wishes, 1) < 0) return error.NoReader;
        defer wishes.?.release();
        _ = wishes.?.call(21, .{ &change, @as(u32, 1) });
        if (f.MFCreateSourceReaderFromURL(&name, wishes.?, &r.reader) < 0) return error.Unreadable;
        errdefer r.close();
        const in = r.reader.?;
        _ = in.call(4, .{ every, @as(i32, 0) });
        if (in.call(4, .{ first_video, @as(i32, 1) }) < 0) return error.Unreadable;
        var own: ?*Object = null;
        if (in.call(5, .{ first_video, @as(u32, 0), &own }) < 0) return error.Unreadable;
        {
            defer own.?.release();
            var turned: u32 = 0;
            if (own.?.call(7, .{ &turn_key, &turned }) >= 0) r.turn = turned % 360;
        }
        var want: ?*Object = null;
        if (f.MFCreateMediaType(&want) < 0) return error.NoReader;
        defer want.?.release();
        if (want.?.call(24, .{ &movie.keys.major, &movie.video }) < 0 or want.?.call(24, .{ &movie.keys.subtype, &rgb32 }) < 0) return error.NoReader;
        if (in.call(7, .{ first_video, @as(?*u32, null), want.? }) < 0) return error.Unreadable;
        try r.shape();
        try r.fetch();
        if (r.after == null) return error.Unreadable;
        r.first_at = r.after_at;
    }
    pub fn close(r: *Reel) void {
        inline for (.{ "now", "after", "reader" }) |name| {
            if (@field(r, name)) |x| x.release();
            @field(r, name) = null;
        }
    }
    pub fn width(r: *const Reel) usize {
        return if (r.turn % 180 == 0) r.w else r.h;
    }
    pub fn height(r: *const Reel) usize {
        return if (r.turn % 180 == 0) r.h else r.w;
    }

    /// The size of the pictures; it may change inside of a film.
    fn shape(r: *Reel) Error!void {
        var is: ?*Object = null;
        if (r.reader.?.call(6, .{ first_video, &is }) < 0) return error.Unreadable;
        defer is.?.release();
        var size: u64 = 0;
        if (is.?.call(8, .{ &movie.keys.frame_size, &size }) < 0) return error.Unreadable;
        r.w = @intCast(size >> 32);
        r.h = @truncate(size);
        if (r.w == 0 or r.h == 0 or r.w > max_side or r.h > max_side) return error.Unreadable;
        var line: u32 = 0;
        r.stride = if (is.?.call(7, .{ &stride_key, &line }) >= 0) @bitCast(line) else @intCast(r.w * 4);
    }
    /// The next picture into `after`, unless the film is over.
    fn fetch(r: *Reel) Error!void {
        while (r.after == null and !r.over) {
            var stream: u32 = 0;
            var flags: u32 = 0;
            var at: i64 = 0;
            var sample: ?*Object = null;
            if (r.reader.?.call(9, .{ first_video, @as(u32, 0), &stream, &flags, &at, &sample }) < 0) return error.Unreadable;
            r.after = sample;
            r.after_at = at;
            // An error, the end, another size.
            if (flags & 1 != 0) return error.Unreadable;
            if (flags & 2 != 0) r.over = true;
            if (flags & 32 != 0) try r.shape();
        }
    }
    /// Goes on to the picture that is seen `at` after the film's start; there
    /// is no way back. False: the film is over by then.
    pub fn seek(r: *Reel, at: i64) Error!bool {
        const slack = second / 5000;
        // (times in files are rounded: a picture may begin a little after its time)
        const when = r.first_at.? + at + slack;
        while (r.after != null and (r.now == null or r.after_at <= when)) {
            if (r.now) |x| {
                x.release();
                if (r.after_at > r.now_at) r.long = r.after_at - r.now_at;
            }
            r.now = r.after;
            r.now_at = r.after_at;
            r.after = null;
            try r.fetch();
        }
        return r.now != null and (r.after != null or when < r.now_at + r.long);
    }
    /// The picture that `seek` found, upright: [height][width][red, green, blue].
    pub fn rgb(r: *const Reel, out: []u8) Error!void {
        const sample = r.now orelse return error.Unreadable;
        var made: ?*Object = null;
        // ConvertToContiguousBuffer
        if (sample.call(41, .{&made}) < 0) return error.Unreadable;
        const buffer = made.?;
        defer buffer.release();
        var first: ?[*]const u8 = null;
        var step: i32 = r.stride;
        var two: ?*Object = null;
        if (buffer.call(0, .{ &flat, &two }) >= 0) {
            defer two.?.release();
            if (two.?.call(3, .{ &first, &step }) >= 0) {
                defer _ = two.?.call(4, .{});
                return r.upright(first.?, step, out);
            }
        }
        var bytes: u32 = 0;
        if (buffer.call(3, .{ &first, @as(?*u32, null), &bytes }) < 0) return error.Unreadable;
        defer _ = buffer.call(4, .{});
        const line: usize = @abs(step);
        if (line < @as(usize, r.w) * 4 or bytes < line * r.h) return error.Unreadable;
        r.upright(if (step < 0) first.? + line * (r.h - 1) else first.?, step, out);
    }
    fn upright(r: *const Reel, first: [*]const u8, step: i32, out: []u8) void {
        const wide = r.width();
        for (0..r.height()) |y| for (0..wide) |x| {
            const at = placeOf(r.w, r.h, r.turn, x, y);
            const off = @as(isize, @intCast(at[1])) * step + @as(isize, @intCast(at[0] * 4));
            const p = if (off >= 0) first + @as(usize, @intCast(off)) else first - @as(usize, @intCast(-off));
            out[(y * wide + x) * 3 ..][0..3].* = .{ p[2], p[1], p[0] };
        };
    }
};
/// Where a point of the upright picture is in the file's.
pub fn placeOf(w: usize, h: usize, turn: u32, x: usize, y: usize) [2]usize {
    return switch (turn) {
        90 => .{ y, h - 1 - x },
        180 => .{ w - 1 - x, h - 1 - y },
        270 => .{ w - 1 - y, x },
        else => .{ x, y },
    };
}

test "a picture is turned" {
    const t = std.testing;
    try t.expectEqual([2]usize{ 5, 1 }, placeOf(8, 4, 0, 5, 1));
    // The first line of what is shown is the file's first column, from below.
    try t.expectEqual([2]usize{ 0, 3 }, placeOf(8, 4, 90, 0, 0));
    try t.expectEqual([2]usize{ 0, 0 }, placeOf(8, 4, 90, 3, 0));
    try t.expectEqual([2]usize{ 7, 3 }, placeOf(8, 4, 180, 0, 0));
    try t.expectEqual([2]usize{ 7, 0 }, placeOf(8, 4, 270, 0, 0));
}
test "a film that was written is read again, at another speed" {
    const Movie = movie.Movie;
    const S = struct {
        const name = "video-reel-test.mp4";
        var picture: [128 * 64 * 3]u8 = undefined;
        extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
        fn remove() void {
            if (comptime on_mac) {
                _ = std.c.unlink(name);
                return;
            }
            _ = DeleteFileW(std.unicode.utf8ToUtf16LeStringLiteral(name));
        }
    };
    S.remove();
    defer S.remove();
    var film: Movie = .{};
    // The N editions of Windows have no encoder.
    film.open(S.name, 128, 64, 12, &.{}) catch return error.SkipZigTest;
    // Each picture is of one grey, lighter than the one before.
    for (0..10) |i| {
        @memset(&S.picture, @intCast(20 + i * 20));
        try film.add(&S.picture);
    }
    try film.finish();
    var r: Reel = .{};
    try r.open(S.name);
    defer r.close();
    try std.testing.expect(r.width() == 128 and r.height() == 64);
    var n: usize = 0;
    while (try r.seek(@intCast(n * second / 24))) : (n += 1) {
        try r.rgb(&S.picture);
        const want: f64 = @floatFromInt(20 + n / 2 * 20);
        try std.testing.expectApproxEqAbs(want, @as(f64, @floatFromInt(S.picture[(30 * 128 + 60) * 3])), 8);
    }
    try std.testing.expect(n >= 19 and n <= 21);
}
