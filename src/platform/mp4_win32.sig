//! Writes an MP4 file (H.264, and AAC when there is sound) with what Windows
//! brings along: Media Foundation. It is loaded when it is needed, because
//! some editions of Windows come without it. One film at a time and thread.
//! On macOS the same names are mp4_mac.sig.
const std = @import("std");
const on_mac = @import("builtin").os.tag == .macos;

pub const Error = error{ NoCodec, CannotWrite, TooLarge };
const Hr = i32;
const Guid = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,

    fn of(comptime text: []const u8) Guid {
        @setEvalBranchQuota(4000);
        const x = std.fmt.parseInt(u64, text[19..23] ++ text[24..36], 16) catch unreachable;
        var g: Guid = .{ .a = std.fmt.parseInt(u32, text[0..8], 16) catch unreachable, .b = std.fmt.parseInt(u16, text[9..13], 16) catch unreachable, .c = std.fmt.parseInt(u16, text[14..18], 16) catch unreachable, .d = undefined };
        std.mem.writeInt(u64, &g.d, x, .big);
        return g;
    }
    /// The kinds of video and sound are all built on one.
    fn kind(first: u32) Guid {
        return .{ .a = first, .b = 0, .c = 0x10, .d = .{ 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71 } };
    }
};
const K = struct {
    const major = Guid.of("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
    const sub = Guid.of("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
    const rate = Guid.of("20332624-fb0d-4d9e-bd0d-cbf6786c102e");
    const interlace = Guid.of("e2724bb8-e676-4806-b4b2-a8d6efb44ccd");
    const size = Guid.of("1652c33d-d6b2-4012-b834-72030849a37d");
    const fps = Guid.of("c459a2e8-3d2c-4e44-b132-fee5156c7bb0");
    const aspect = Guid.of("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6");
    const matrix = Guid.of("3e23d450-2c75-4d25-a00e-b91670d12327");
    const range = Guid.of("c21b8ee5-b956-4071-8daf-325edf5cab11");
    const channels = Guid.of("37e48bf5-645e-4c5b-89de-ada9e29b696a");
    const hertz = Guid.of("5faeeae7-0290-4c31-9e8a-c534f68d9dba");
    const bytes = Guid.of("1aab75c8-cfef-451c-ab95-ac034b8e1731");
    const block = Guid.of("322de230-9eeb-43bd-ab7a-ff412251541d");
    const bits = Guid.of("f2deb57f-40fa-4764-aa33-ed4f2d1ff669");
    const video = Guid.kind(0x73646976);
    const audio = Guid.kind(0x73647561);
    const h264 = Guid.kind(0x34363248);
    const nv12 = Guid.kind(0x3231564E);
    const aac = Guid.kind(0x1610);
    const pcm = Guid.kind(1);
};

const Com = extern struct {
    table: [*]const *const anyopaque,

    fn call(c: *Com, comptime at: usize, args: anytype) Hr {
        const f = c.table[at];
        return switch (args.len) {
            0 => @as(*const fn (*Com) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c),
            1 => @as(*const fn (*Com, @TypeOf(args[0])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0]),
            2 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1]),
            3 => @as(*const fn (*Com, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.winapi) Hr, @ptrCast(@alignCast(f)))(c, args[0], args[1], args[2]),
            else => @compileError("too many arguments"),
        };
    }
    fn drop(c: *Com) void {
        _ = c.call(2, .{});
    }
    fn number(c: *Com, key: *const Guid, v: u32) bool {
        return c.call(21, .{ @as(*const Guid, key), @as(u32, v) }) >= 0;
    }
    fn pair(c: *Com, key: *const Guid, a: u32, b: u32) bool {
        return c.call(22, .{ @as(*const Guid, key), (@as(u64, a) << 32) | b }) >= 0;
    }
    fn guid(c: *Com, key: *const Guid, v: *const Guid) bool {
        return c.call(24, .{ @as(*const Guid, key), @as(*const Guid, v) }) >= 0;
    }
};

const Win = struct {
    extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) Hr;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;
    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
};
const Calls = struct {
    MFStartup: *const fn (u32, u32) callconv(.winapi) Hr,
    MFShutdown: *const fn () callconv(.winapi) Hr,
    MFCreateMediaType: *const fn (*?*Com) callconv(.winapi) Hr,
    MFCreateMemoryBuffer: *const fn (u32, *?*Com) callconv(.winapi) Hr,
    MFCreateSample: *const fn (*?*Com) callconv(.winapi) Hr,
    MFCreateSinkWriterFromURL: *const fn ([*:0]const u16, ?*Com, ?*Com, *?*Com) callconv(.winapi) Hr,

    fn load(c: *Calls) bool {
        // Only from Windows' own folder.
        const a = Win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("mfplat.dll"), null, 0x800) orelse return false;
        const b = Win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("mfreadwrite.dll"), null, 0x800) orelse return false;
        inline for (@typeInfo(Calls).@"struct".field_names) |name| {
            const at = Win.GetProcAddress(a, name) orelse Win.GetProcAddress(b, name) orelse return false;
            @field(c, name) = @ptrCast(@alignCast(at));
        }
        return true;
    }
};

/// RGBA to one plane of light and one of both colours in turns, a quarter as
/// large: BT.709, 16 to 235. `stride` and the steps are bytes a line.
pub fn planes(px: []const u8, stride: usize, w: usize, h: usize, light: [*]u8, light_step: usize, colour: [*]u8, colour_step: usize) void {
    for (0..h) |y| for (0..w) |x| {
        const p = px[y * stride + x * 4 ..][0..3];
        light[y * light_step + x] = @intCast((@as(i32, p[0]) * 47 + @as(i32, p[1]) * 157 + @as(i32, p[2]) * 16 + 4224) >> 8);
    };
    var y: usize = 0;
    while (y < h) : (y += 2) {
        var x: usize = 0;
        while (x < w) : (x += 2) {
            var c: [3]i32 = @splat(0);
            for ([_]usize{ y * stride + x * 4, y * stride + x * 4 + 4, (y + 1) * stride + x * 4, (y + 1) * stride + x * 4 + 4 }) |at| for (&c, px[at..][0..3]) |*v, q| {
                v.* += q;
            };
            const to = colour + y / 2 * colour_step + x;
            to[0] = @intCast(std.math.clamp(((c[0] * -26 + c[1] * -87 + c[2] * 112 + 512) >> 10) + 128, 16, 240));
            to[1] = @intCast(std.math.clamp(((c[0] * 112 + c[1] * -102 + c[2] * -10 + 512) >> 10) + 128, 16, 240));
        }
    }
}

pub const Film = if (on_mac) @import("mp4_mac.sig").Film else struct {
    calls: Calls = undefined,
    writer: ?*Com = null,
    com: bool = false,
    started: bool = false,
    /// Both sides even, as H.264 has it: a last odd line is left out.
    w: u32 = 0,
    h: u32 = 0,
    fps: f64 = 0,
    video: u32 = 0,
    audio: u32 = 0,
    rate: u32 = 0,
    channels: u32 = 0,
    frames: u64 = 0,
    samples: u64 = 0,

    pub const Sound = struct { rate: u32, channels: u16 };

    /// `path` for Windows, ending with a zero. Sound has 44100 or 48000
    /// samples a second and one or two channels.
    pub fn open(f: *Film, path: [*:0]const u16, w: u32, h: u32, fps: f64, heard: ?Sound) Error!void {
        f.* = .{};
        errdefer f.close();
        if (w < 48 or h < 48 or w > 4096 or h > 4096 or !(fps > 0 and fps <= 240)) return error.TooLarge;
        f.w = w & ~@as(u32, 1);
        f.h = h & ~@as(u32, 1);
        f.fps = fps;
        f.com = Win.CoInitializeEx(null, 0) >= 0;
        if (!f.calls.load()) return error.NoCodec;
        if (f.calls.MFStartup(0x0002_0070, 1) < 0) return error.NoCodec;
        f.started = true;
        if (f.calls.MFCreateSinkWriterFromURL(path, null, null, &f.writer) < 0) return error.CannotWrite;
        const out = f.writer.?;
        const ticks: u32 = @intFromFloat(@round(fps * 1000));
        // About 0.12 bits for each point, as good players' films have.
        const bits = std.math.clamp(@as(f64, @floatFromInt(@as(u64, f.w) * f.h)) * fps * 0.12, 600_000, 40_000_000);
        inline for (.{ &K.h264, &K.nv12 }, 0..) |of, i| {
            const t = try f.kind(&K.video, of);
            defer t.drop();
            if (!t.pair(&K.size, f.w, f.h) or !t.pair(&K.fps, ticks, 1000) or !t.pair(&K.aspect, 1, 1) or !t.number(&K.interlace, 2) or !t.number(&K.matrix, 1) or !t.number(&K.range, 2)) return error.NoCodec;
            if (i == 0) {
                if (!t.number(&K.rate, @intFromFloat(bits)) or out.call(3, .{ @as(*Com, t), @as(*u32, &f.video) }) < 0) return error.NoCodec;
            } else if (out.call(4, .{ @as(u32, f.video), @as(*Com, t), @as(?*Com, null) }) < 0) return error.NoCodec;
        }
        if (heard) |s| {
            if ((s.rate != 44100 and s.rate != 48000) or s.channels < 1 or s.channels > 2) return error.NoCodec;
            f.rate = s.rate;
            f.channels = s.channels;
            inline for (.{ &K.aac, &K.pcm }, 0..) |of, i| {
                const t = try f.kind(&K.audio, of);
                defer t.drop();
                if (!t.number(&K.bits, 16) or !t.number(&K.hertz, s.rate) or !t.number(&K.channels, s.channels)) return error.NoCodec;
                if (i == 0) {
                    if (!t.number(&K.bytes, 20_000) or out.call(3, .{ @as(*Com, t), @as(*u32, &f.audio) }) < 0) return error.NoCodec;
                } else {
                    if (!t.number(&K.block, s.channels * 2) or !t.number(&K.bytes, s.rate * s.channels * 2)) return error.NoCodec;
                    if (out.call(4, .{ @as(u32, f.audio), @as(*Com, t), @as(?*Com, null) }) < 0) return error.NoCodec;
                }
            }
        }
        if (out.call(5, .{}) < 0) return error.CannotWrite;
    }
    fn kind(f: *Film, major: *const Guid, sub: *const Guid) Error!*Com {
        var t: ?*Com = null;
        if (f.calls.MFCreateMediaType(&t) < 0) return error.NoCodec;
        if (!t.?.guid(&K.major, major) or !t.?.guid(&K.sub, sub)) {
            t.?.drop();
            return error.NoCodec;
        }
        return t.?;
    }

    /// The next frame, RGBA, `stride` bytes a line.
    pub fn frame(f: *Film, px: []const u8, stride: usize) Error!void {
        const n = @as(usize, f.w) * f.h;
        const b = try f.buffer(n * 3 / 2);
        defer b.drop();
        {
            const out = try lock(b, n * 3 / 2);
            defer _ = b.call(4, .{});
            planes(px, stride, f.w, f.h, out.ptr, f.w, out.ptr + n, f.w);
        }
        const from = f.time(f.frames);
        f.frames += 1;
        try f.send(f.video, b, from, f.time(f.frames) - from);
    }
    fn time(f: *const Film, n: u64) i64 {
        return @intFromFloat(@round(@as(f64, @floatFromInt(n)) * 10_000_000 / f.fps));
    }
    /// The next sound: samples of all channels in turn.
    pub fn sound(f: *Film, list: []const i16) Error!void {
        if (list.len == 0 or f.channels == 0) return;
        const bytes = std.mem.sliceAsBytes(list);
        const b = try f.buffer(bytes.len);
        defer b.drop();
        @memcpy(try lock(b, bytes.len), bytes);
        _ = b.call(4, .{});
        const from: i64 = @intCast(f.samples * 10_000_000 / f.rate);
        f.samples += list.len / f.channels;
        const to: i64 = @intCast(f.samples * 10_000_000 / f.rate);
        try f.send(f.audio, b, from, to - from);
    }
    fn buffer(f: *Film, n: usize) Error!*Com {
        var b: ?*Com = null;
        if (f.calls.MFCreateMemoryBuffer(@intCast(n), &b) < 0) return error.CannotWrite;
        if (b.?.call(6, .{@as(u32, @intCast(n))}) < 0) {
            b.?.drop();
            return error.CannotWrite;
        }
        return b.?;
    }
    fn lock(b: *Com, n: usize) Error![]u8 {
        var at: [*]u8 = undefined;
        if (b.call(3, .{ @as(*[*]u8, &at), @as(?*u32, null), @as(?*u32, null) }) < 0) return error.CannotWrite;
        return at[0..n];
    }
    fn send(f: *Film, stream: u32, b: *Com, from: i64, long: i64) Error!void {
        var s: ?*Com = null;
        if (f.calls.MFCreateSample(&s) < 0) return error.CannotWrite;
        defer s.?.drop();
        if (s.?.call(42, .{@as(*Com, b)}) < 0 or s.?.call(36, .{@as(i64, from)}) < 0 or s.?.call(38, .{@as(i64, long)}) < 0) return error.CannotWrite;
        if (f.writer.?.call(6, .{ @as(u32, stream), @as(*Com, s.?) }) < 0) return error.CannotWrite;
    }
    /// Writes what is left. Without it the file can not be played.
    pub fn finish(f: *Film) Error!void {
        const ok = f.writer.?.call(11, .{}) >= 0;
        f.close();
        if (!ok) return error.CannotWrite;
    }
    /// Gives everything back, also half way.
    pub fn close(f: *Film) void {
        if (f.writer) |x| x.drop();
        f.writer = null;
        if (f.started) _ = f.calls.MFShutdown();
        f.started = false;
        if (f.com) Win.CoUninitialize();
        f.com = false;
    }
};

test "mp4: a film with sound" {
    const t = std.testing;
    const S = struct {
        var px: [320 * 200 * 4]u8 = undefined;
        var wave: [4800 * 2]i16 = undefined;
    };
    var f: Film = .{};
    const path = std.unicode.utf8ToUtf16LeStringLiteral("mp4-test.mp4");
    if (on_mac) _ = @import("mp4_mac.sig");
    f.open(path, 320, 200, 10, .{ .rate = 48000, .channels = 2 }) catch |err| switch (err) {
        error.NoCodec => return error.SkipZigTest,
        else => return err,
    };
    for (0..20) |k| {
        for (0..200) |y| for (0..320) |x| {
            S.px[(y * 320 + x) * 4 ..][0..4].* = if (x / 40 == k % 8) .{ 230, 30, 30, 255 } else .{ 30, @intCast(y), 200, 255 };
        };
        try f.frame(&S.px, 320 * 4);
        for (&S.wave, 0..) |*v, i| v.* = @intFromFloat(@sin(@as(f32, @floatFromInt(i / 2)) * 0.06) * 8000);
        try f.sound(&S.wave);
    }
    try f.finish();
    try t.expectEqual(20, f.frames);
}

/// Milliseconds for one film of `frames` pictures, all sound side by side.
fn spoken(f: *Film, px: []u8, frames: usize, fps: f64, rate: u32) !u64 {
    const S = struct {
        var wave: [4096 * 2]i16 = undefined;
    };
    const now = @import("objc").film.nowMs;
    const began = now();
    const path = std.unicode.utf8ToUtf16LeStringLiteral("mp4-long.mp4");
    try f.open(path, 320, 240, fps, .{ .rate = rate, .channels = 2 });
    var at: usize = 0;
    for (0..frames) |k| {
        for (px, 0..) |*v, i| v.* = @truncate(i * 7 / 64 + k * 9);
        try f.frame(px, 320 * 4);
        const until: usize = @intFromFloat(@as(f64, @floatFromInt(k + 1)) * @as(f64, @floatFromInt(rate)) / fps);
        while (at < until) {
            const some = @min(4096, until - at);
            for (S.wave[0 .. some * 2], 0..) |*v, i| v.* = @intFromFloat(@sin(@as(f32, @floatFromInt(at + i / 2)) * 0.06) * 8000);
            try f.sound(S.wave[0 .. some * 2]);
            at += some;
        }
    }
    try f.finish();
    return now() - began;
}
test "mp4: on a Mac pictures and sound do not wait for each other" {
    if (!on_mac) return error.SkipZigTest;
    const film = @import("objc").film;
    const S = struct {
        var px: [320 * 240 * 4]u8 = undefined;
        var f: Film = .{};
    };
    for ([_]struct { usize, f64, u32 }{ .{ 24, 12, 48000 }, .{ 49, 24, 48000 }, .{ 24, 12, 44100 }, .{ 7, 24, 48000 }, .{ 720, 24, 48000 } }) |x| {
        const ms = spoken(&S.f, &S.px, x[0], x[1], x[2]) catch |err| {
            std.debug.print("  {d} pictures at {d}: {s} {s}\n", .{ x[0], x[1], @errorName(err), film.trouble });
            return err;
        };
        var r: film.Reader = .{};
        try r.open("mp4-long.mp4");
        defer r.close();
        var n: usize = 0;
        while (try r.next()) |p| : (n += 1) p.drop();
        std.debug.print("  {d} pictures at {d}: {d} ms, {d} come back\n", .{ x[0], x[1], ms, n });
        try std.testing.expectEqual(x[0], n);
        try std.testing.expect(ms < 20_000);
    }
}
