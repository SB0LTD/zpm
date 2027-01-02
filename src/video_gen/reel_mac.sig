//! What reel.sig promises, on a Mac: a film's pictures one after the other, by
//! AVFoundation (platform/macos/film.sig), which opens MP4, MOV and M4V. AVI,
//! MKV and WebM are no films to it.
const std = @import("std");
const film = @import("objc").film;
const shared = @import("reel.sig");
const Error = shared.Error;
const second = shared.second;

pub const Reel = struct {
    in: film.Reader = .{},
    /// Of the file's pictures; they may have to be turned.
    w: u32 = 0,
    h: u32 = 0,
    /// The picture that is seen now and the one after it, and when each begins.
    now: ?film.Reader.Picture = null,
    now_at: i64 = 0,
    after: ?film.Reader.Picture = null,
    after_at: i64 = 0,
    first_at: ?i64 = null,
    /// How long the last picture was seen.
    long: i64 = second / 24,
    over: bool = false,

    pub fn open(r: *Reel, path: []const u8) Error!void {
        r.* = .{};
        r.in.open(path) catch |e| return if (e == error.NoCodec) error.NoReader else error.Unreadable;
        errdefer r.close();
        try r.fetch();
        const first = r.after orelse return error.Unreadable;
        try r.shape(first);
        r.first_at = r.after_at;
    }
    pub fn close(r: *Reel) void {
        if (r.now) |p| p.drop();
        if (r.after) |p| p.drop();
        r.now = null;
        r.after = null;
        r.in.close();
    }
    pub fn width(r: *const Reel) usize {
        return if (r.in.turn % 180 == 0) r.w else r.h;
    }
    pub fn height(r: *const Reel) usize {
        return if (r.in.turn % 180 == 0) r.h else r.w;
    }
    /// The size of the pictures; it may change inside of a film.
    fn shape(r: *Reel, p: film.Reader.Picture) Error!void {
        const w = p.width();
        const h = p.height();
        if (w == 0 or h == 0 or w > shared.max_side or h > shared.max_side) return error.Unreadable;
        r.w = @intCast(w);
        r.h = @intCast(h);
    }
    /// The next picture into `after`, unless the film is over.
    fn fetch(r: *Reel) Error!void {
        while (r.after == null and !r.over) {
            const p = (r.in.next() catch return error.Unreadable) orelse {
                r.over = true;
                return;
            };
            r.after_at = p.at.in(second) orelse {
                p.drop();
                continue;
            };
            r.after = p;
        }
    }
    /// Goes on to the picture that is seen `at` after the film's start; there
    /// is no way back. False: the film is over by then.
    pub fn seek(r: *Reel, at: i64) Error!bool {
        const slack = second / 5000;
        // (times in files are rounded: a picture may begin a little after its time)
        const when = r.first_at.? + at + slack;
        while (r.after) |next| {
            if (r.now != null and r.after_at > when) break;
            if (r.now) |p| {
                p.drop();
                if (r.after_at > r.now_at) r.long = r.after_at - r.now_at;
            }
            r.now = next;
            r.now_at = r.after_at;
            r.after = null;
            try r.shape(next);
            try r.fetch();
        }
        return r.now != null and (r.after != null or when < r.now_at + r.long);
    }
    /// The picture that `seek` found, upright: [height][width][red, green, blue].
    pub fn rgb(r: *const Reel, out: []u8) Error!void {
        const p = r.now orelse return error.Unreadable;
        const seen = p.look() orelse return error.Unreadable;
        defer p.leave();
        if (seen.step < @as(usize, r.w) * 4) return error.Unreadable;
        const wide = r.width();
        for (0..r.height()) |y| for (0..wide) |x| {
            const at = shared.placeOf(r.w, r.h, r.in.turn, x, y);
            const c = seen.first[at[1] * seen.step + at[0] * 4 ..][0..3];
            out[(y * wide + x) * 3 ..][0..3].* = .{ c[2], c[1], c[0] };
        };
    }
};
