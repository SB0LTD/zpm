//! What movie.sig promises, on a Mac: pictures, and sound if there is any, to
//! an MP4 file with H.264 and AAC, by AVFoundation (platform/macos/film.sig).
const std = @import("std");
const film = @import("objc").film;
const movie = @import("movie.sig");
const Error = movie.Error;

pub const Movie = struct {
    out: film.Writer = .{},
    wide: u32 = 0,
    high: u32 = 0,
    rate: u32 = 24,
    frames: u32 = 0,
    /// One channel, `sound_rate` samples a second, for the whole film. It goes
    /// in along with the pictures: the writer waits for the one that is behind.
    sound: []const i16 = &.{},
    sent: usize = 0,

    pub const sound_rate = 48_000;

    /// `path` must not be there yet. Sides are even.
    pub fn open(self: *Movie, path: []const u8, wide: u32, high: u32, rate: u32, sound: []const i16) Error!void {
        std.debug.assert(wide % 2 == 0 and high % 2 == 0 and rate != 0);
        self.* = .{ .wide = wide, .high = high, .rate = rate, .sound = sound };
        // About a third of a bit for a pixel: moving fine grain stays.
        const bits = std.math.clamp(@as(u64, wide) * high * rate * 35 / 100, 400_000, 40_000_000);
        self.out.open(path, wide, high, @intCast(bits), self.ticks(), if (sound.len != 0) .{ .rate = sound_rate, .channels = 1, .bits_a_second = 128_000 } else null) catch |e| return wrong(e);
    }
    fn wrong(e: film.Error) Error {
        movie.trouble = film.trouble;
        return if (e == error.NoCodec) error.NoEncoder else error.Unwritable;
    }
    /// A second has so many of which a picture takes a thousand.
    fn ticks(self: *const Movie) i32 {
        return @intCast(@as(u64, @min(self.rate, 1000)) * 1000);
    }
    fn when(self: *const Movie, frame: u32) film.Time {
        return .{ .value = @as(i64, frame) * 1000, .scale = self.ticks() };
    }
    /// The sound up to sample `until`.
    fn speak(self: *Movie, until: usize) Error!void {
        const end: usize = @min(until, self.sound.len);
        while (self.sent < end) {
            const part = self.sound[self.sent..@min(end, self.sent + 4096)];
            self.out.speak(part) catch |e| return wrong(e);
            self.sent += part.len;
        }
    }

    /// The next picture: [y][x][red, green, blue].
    pub fn add(self: *Movie, rgb: []const u8) Error!void {
        std.debug.assert(rgb.len == @as(usize, self.wide) * self.high * 3);
        const c = self.out.canvas() catch |e| return wrong(e);
        movie.toPlanes(rgb, self.wide, c.light, c.light_step, c.colour, c.colour_step);
        self.out.add(c, self.when(self.frames)) catch |e| return wrong(e);
        self.frames += 1;
        try self.speak(@intCast(@as(u64, self.frames) * sound_rate / self.rate));
    }
    /// The file is whole after this.
    pub fn finish(self: *Movie) Error!void {
        defer self.out.close();
        self.out.lastPicture();
        try self.speak(self.sound.len);
        self.out.finish(self.when(self.frames)) catch |e| return wrong(e);
    }
    /// The file is of no use.
    pub fn drop(self: *Movie) void {
        self.out.close();
    }
};
