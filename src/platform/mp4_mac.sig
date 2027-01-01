//! What mp4_win32.sig promises, on a Mac: an MP4 file with H.264, and AAC
//! when there is sound, by AVFoundation (macos/film.sig).
const std = @import("std");
const film = @import("objc").film;
const shared = @import("mp4_win32.sig");
const Error = shared.Error;

pub const Film = struct {
    out: film.Writer = .{},
    /// Both sides even, as H.264 has it: a last odd line is left out.
    w: u32 = 0,
    h: u32 = 0,
    fps: f64 = 0,
    rate: u32 = 0,
    channels: u32 = 0,
    frames: u64 = 0,
    samples: u64 = 0,

    pub const Sound = struct { rate: u32, channels: u16 };

    /// `path` in UTF-16 as on Windows, ending with a zero. Sound has 44100 or
    /// 48000 samples a second and one or two channels.
    pub fn open(f: *Film, path: [*:0]const u16, w: u32, h: u32, fps: f64, heard: ?Sound) Error!void {
        f.* = .{};
        errdefer f.close();
        if (w < 48 or h < 48 or w > 4096 or h > 4096 or !(fps > 0 and fps <= 240)) return error.TooLarge;
        f.w = w & ~@as(u32, 1);
        f.h = h & ~@as(u32, 1);
        f.fps = fps;
        if (heard) |s| {
            if ((s.rate != 44100 and s.rate != 48000) or s.channels < 1 or s.channels > 2) return error.NoCodec;
            f.rate = s.rate;
            f.channels = s.channels;
        }
        var name: [4096]u8 = undefined;
        const from = std.mem.span(path);
        if (from.len * 3 >= name.len) return error.CannotWrite;
        const n = std.unicode.utf16LeToUtf8(&name, from) catch return error.CannotWrite;
        name[n] = 0;
        // A file of this name is written anew; AVFoundation would refuse it.
        _ = std.c.unlink(name[0..n :0].ptr);
        // About 0.12 bits for each point, as good players' films have.
        const bits = std.math.clamp(@as(f64, @floatFromInt(@as(u64, f.w) * f.h)) * fps * 0.12, 600_000, 40_000_000);
        f.out.open(name[0..n], f.w, f.h, @intFromFloat(bits), f.ticks(), if (heard) |s| .{ .rate = s.rate, .channels = s.channels, .bits_a_second = 160_000 } else null) catch |e| return wrong(e);
    }
    fn wrong(e: film.Error) Error {
        return if (e == error.NoCodec) error.NoCodec else error.CannotWrite;
    }
    /// A second has so many of which a picture takes a thousand.
    fn ticks(f: *const Film) i32 {
        return @intFromFloat(@max(1, @round(f.fps * 1000)));
    }
    fn time(f: *const Film, n: u64) film.Time {
        return .{ .value = @intCast(n * 1000), .scale = f.ticks() };
    }
    /// The next frame, RGBA, `stride` bytes a line.
    pub fn frame(f: *Film, px: []const u8, stride: usize) Error!void {
        const c = f.out.canvas() catch |e| return wrong(e);
        shared.planes(px, stride, f.w, f.h, c.light, c.light_step, c.colour, c.colour_step);
        f.out.add(c, f.time(f.frames)) catch |e| return wrong(e);
        f.frames += 1;
    }
    /// The next sound: samples of all channels in turn.
    pub fn sound(f: *Film, list: []const i16) Error!void {
        if (list.len == 0 or f.channels == 0) return;
        f.out.speak(list) catch |e| return wrong(e);
        f.samples += list.len / f.channels;
    }
    /// Writes what is left. Without it the file can not be played.
    pub fn finish(f: *Film) Error!void {
        defer f.close();
        f.out.lastPicture();
        f.out.finish(f.time(f.frames)) catch |e| return wrong(e);
    }
    /// Gives everything back, also half way.
    pub fn close(f: *Film) void {
        f.out.close();
    }
};
