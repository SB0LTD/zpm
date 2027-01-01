//! Pictures, and sound if there is any, to an MP4 file with H.264 and AAC, by the encoders that come
//! with Windows (Media Foundation). Nothing else is needed; a Windows without
//! them (the N editions) says so.
//!
//! GUIDs and the order of the calls are those of mfapi.h, mfobjects.h and
//! mfreadwrite.h. On macOS the same names are movie_mac.sig.
const std = @import("std");
const on_mac = @import("builtin").os.tag == .macos;

pub const Error = error{
    /// Windows has no encoder for this, or it does not take this size.
    NoEncoder,
    /// The file can not be written.
    Unwritable,
};

pub const Guid = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,

    pub fn of(comptime text: *const [36]u8) Guid {
        @setEvalBranchQuota(4000);
        var tail: [8]u8 = undefined;
        const rest = text[19..23] ++ text[24..36];
        for (&tail, 0..) |*x, i| x.* = std.fmt.parseInt(u8, rest[2 * i ..][0..2], 16) catch unreachable;
        return .{
            .a = std.fmt.parseInt(u32, text[0..8], 16) catch unreachable,
            .b = std.fmt.parseInt(u16, text[9..13], 16) catch unreachable,
            .c = std.fmt.parseInt(u16, text[14..18], 16) catch unreachable,
            .d = tail,
        };
    }
};
pub const keys = struct {
    pub const major: Guid = .of("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
    pub const subtype: Guid = .of("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
    pub const frame_size: Guid = .of("1652c33d-d6b2-4012-b834-72030849a37d");
    pub const frame_rate: Guid = .of("c459a2e8-3d2c-4e44-b132-fee5156c7bb0");
    pub const pixel_aspect: Guid = .of("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6");
    pub const interlace: Guid = .of("e2724bb8-e676-4806-b4b2-a8d6efb44ccd");
    pub const transfer: Guid = .of("5fb0fce9-be5c-4935-a811-ec838f8eed93");
    pub const primaries: Guid = .of("dbfbe4d7-0740-4ee0-8192-850ab0e21935");
    pub const matrix: Guid = .of("3e23d450-2c75-4d25-a00e-b91670d12327");
    pub const range: Guid = .of("c21b8ee5-b956-4071-8daf-325edf5cab11");
    pub const bit_rate: Guid = .of("20332624-fb0d-4d9e-bd0d-cbf6786c102e");
    pub const profile: Guid = .of("ad76a80b-2d5c-4e0b-b375-64e520137036");
    pub const voices: Guid = .of("37e48bf5-645e-4c5b-89de-ada9e29b696a");
    pub const samples: Guid = .of("5faeeae7-0290-4c31-9e8a-c534f68d9dba");
    pub const bytes: Guid = .of("1aab75c8-cfef-451c-ab95-ac034b8e1731");
    pub const block: Guid = .of("322de230-9eeb-43bd-ab7a-ff412251541d");
    pub const depth: Guid = .of("f2deb57f-40fa-4764-aa33-ed4f2d1ff669");
};
pub const video: Guid = .of("73646976-0000-0010-8000-00aa00389b71");
pub const h264: Guid = .of("34363248-0000-0010-8000-00aa00389b71");
pub const audio: Guid = .of("73647561-0000-0010-8000-00aa00389b71");
pub const aac: Guid = .of("00001610-0000-0010-8000-00aa00389b71");
pub const pcm: Guid = .of("00000001-0000-0010-8000-00aa00389b71");
pub const nv12: Guid = .of("3231564e-0000-0010-8000-00aa00389b71");

const Result = i32;

/// A COM object: a table of functions, called by their place in it.
pub const Object = opaque {
    pub fn call(self: *Object, comptime place: usize, args: anytype) Result {
        const table: *const [*]const *const anyopaque = @ptrCast(@alignCast(self));
        const Args = @TypeOf(args);
        const types = @typeInfo(Args).@"struct".field_types;
        const f = table.*[place];
        return switch (types.len) {
            0 => @as(*const fn (*Object) callconv(.winapi) Result, @ptrCast(f))(self),
            1 => @as(*const fn (*Object, types[0]) callconv(.winapi) Result, @ptrCast(f))(self, args[0]),
            2 => @as(*const fn (*Object, types[0], types[1]) callconv(.winapi) Result, @ptrCast(f))(self, args[0], args[1]),
            3 => @as(*const fn (*Object, types[0], types[1], types[2]) callconv(.winapi) Result, @ptrCast(f))(self, args[0], args[1], args[2]),
            6 => @as(*const fn (*Object, types[0], types[1], types[2], types[3], types[4], types[5]) callconv(.winapi) Result, @ptrCast(f))(self, args[0], args[1], args[2], args[3], args[4], args[5]),
            else => comptime unreachable,
        };
    }
    pub fn release(self: *Object) void {
        _ = self.call(2, .{});
    }
};
// Places in the tables: IMFAttributes 3 to 32, IMFSample from 33.
const set_uint32 = 21;
const set_uint64 = 22;
const set_guid = 24;
const sample_set_time = 36;
const sample_set_duration = 38;
const sample_add_buffer = 42;
const buffer_lock = 3;
const buffer_unlock = 4;
const buffer_set_length = 6;
const writer_add_stream = 3;
const writer_set_input = 4;
const writer_begin = 5;
const writer_write = 6;
const writer_finalize = 11;

const Library = opaque {};
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*Library;
extern "kernel32" fn GetProcAddress(*Library, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

/// Media Foundation, taken from the system when it is first needed.
pub const Foundation = struct {
    CoInitializeEx: *const fn (?*anyopaque, u32) callconv(.winapi) Result,
    MFStartup: *const fn (u32, u32) callconv(.winapi) Result,
    MFCreateMediaType: *const fn (*?*Object) callconv(.winapi) Result,
    MFCreateSample: *const fn (*?*Object) callconv(.winapi) Result,
    MFCreateAttributes: *const fn (*?*Object, u32) callconv(.winapi) Result,
    MFCreateMemoryBuffer: *const fn (u32, *?*Object) callconv(.winapi) Result,
    MFCreateSinkWriterFromURL: *const fn ([*:0]const u16, ?*Object, ?*Object, *?*Object) callconv(.winapi) Result,
    MFCreateSourceReaderFromURL: *const fn ([*:0]const u16, ?*Object, *?*Object) callconv(.winapi) Result,

    var here: ?Foundation = null;

    pub fn get() Error!*const Foundation {
        if (here) |*h| return h;
        var f: Foundation = undefined;
        const system_folder_only = 0x800;
        const libraries = [_]*Library{
            LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("ole32.dll"), null, system_folder_only) orelse return error.NoEncoder,
            LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("mfplat.dll"), null, system_folder_only) orelse return error.NoEncoder,
            LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("mfreadwrite.dll"), null, system_folder_only) orelse return error.NoEncoder,
        };
        inline for (@typeInfo(Foundation).@"struct".field_names) |name| {
            @field(f, name) = for (libraries) |l| {
                if (GetProcAddress(l, name)) |p| break @ptrCast(p);
            } else return error.NoEncoder;
        }
        // Many threads; another way chosen before is as good.
        _ = f.CoInitializeEx(null, 0);
        const version = 0x0002_0070;
        const without_network = 1;
        if (f.MFStartup(version, without_network) < 0) return error.NoEncoder;
        here = f;
        return &here.?;
    }
};

var trouble_buf: [96]u8 = undefined;
/// What failed last, for the log.
pub var trouble: []const u8 = "";
fn check(comptime what: []const u8, result: Result, failure: Error) Error!void {
    if (result >= 0) return;
    trouble = std.fmt.bufPrint(&trouble_buf, "{s} gave 0x{x:0>8}", .{ what, @as(u32, @bitCast(result)) }) catch what;
    return failure;
}
fn two(high: u32, low: u32) u64 {
    return (@as(u64, high) << 32) | low;
}

pub const Movie = if (on_mac) @import("movie_mac.sig").Movie else struct {
    f: *const Foundation = undefined,
    writer: ?*Object = null,
    stream: u32 = 0,
    wide: u32 = 0,
    high: u32 = 0,
    rate: u32 = 24,
    frames: u32 = 0,
    /// One channel, `sound_rate` samples a second, for the whole film. It goes
    /// in along with the pictures: the writer waits for the stream that is
    /// behind.
    sound: []const i16 = &.{},
    sound_stream: u32 = 0,
    sent: usize = 0,

    /// What Windows' encoder takes.
    pub const sound_rate = 48_000;

    /// `path` must not be there yet. Sides are even.
    pub fn open(self: *Movie, path: []const u8, wide: u32, high: u32, rate: u32, sound: []const i16) Error!void {
        std.debug.assert(wide % 2 == 0 and high % 2 == 0 and rate != 0);
        self.* = .{ .f = try .get(), .wide = wide, .high = high, .rate = rate, .sound = sound };
        var name: [2048:0]u16 = undefined;
        if (path.len >= name.len) return error.Unwritable;
        const n = std.unicode.wtf8ToWtf16Le(&name, path) catch return error.Unwritable;
        name[n] = 0;
        try check("MFCreateSinkWriterFromURL", self.f.MFCreateSinkWriterFromURL(&name, null, null, &self.writer), error.Unwritable);
        errdefer self.close();
        const out = try self.kind(&h264);
        defer out.release();
        // About a third of a bit for a pixel: moving fine grain stays.
        const bits = @as(u64, wide) * high * rate * 35 / 100;
        try check("bit rate", out.call(set_uint32, .{ &keys.bit_rate, @as(u32, @intCast(std.math.clamp(bits, 400_000, 40_000_000))) }), error.NoEncoder);
        const high_profile = 100;
        try check("profile", out.call(set_uint32, .{ &keys.profile, @as(u32, high_profile) }), error.NoEncoder);
        try check("AddStream", self.writer.?.call(writer_add_stream, .{ out, &self.stream }), error.NoEncoder);
        const in = try self.kind(&nv12);
        defer in.release();
        try check("SetInputMediaType", self.writer.?.call(writer_set_input, .{ self.stream, in, @as(?*Object, null) }), error.NoEncoder);
        if (sound.len != 0) try self.openSound();
        try check("BeginWriting", self.writer.?.call(writer_begin, .{}), error.NoEncoder);
    }
    /// What both ends have in common.
    fn kind(self: *const Movie, subtype: *const Guid) Error!*Object {
        var made: ?*Object = null;
        try check("MFCreateMediaType", self.f.MFCreateMediaType(&made), error.NoEncoder);
        const t = made.?;
        errdefer t.release();
        const progressive = 2;
        const bt709 = 1;
        const bt709_primaries = 2;
        const bt709_transfer = 5;
        const from_16_to_235 = 2;
        try check("major type", t.call(set_guid, .{ &keys.major, &video }), error.NoEncoder);
        try check("subtype", t.call(set_guid, .{ &keys.subtype, subtype }), error.NoEncoder);
        try check("size", t.call(set_uint64, .{ &keys.frame_size, two(self.wide, self.high) }), error.NoEncoder);
        try check("rate", t.call(set_uint64, .{ &keys.frame_rate, two(self.rate, 1) }), error.NoEncoder);
        try check("pixels", t.call(set_uint64, .{ &keys.pixel_aspect, two(1, 1) }), error.NoEncoder);
        for ([_]struct { *const Guid, u32 }{ .{ &keys.interlace, progressive }, .{ &keys.matrix, bt709 }, .{ &keys.primaries, bt709_primaries }, .{ &keys.transfer, bt709_transfer }, .{ &keys.range, from_16_to_235 } }) |x| {
            try check("colours", t.call(set_uint32, .{ x[0], x[1] }), error.NoEncoder);
        }
        return t;
    }
    fn openSound(self: *Movie) Error!void {
        const bytes_a_second = 16_000;
        const out = try self.voice(&aac, 1, bytes_a_second);
        defer out.release();
        try check("AddStream for sound", self.writer.?.call(writer_add_stream, .{ out, &self.sound_stream }), error.NoEncoder);
        const in = try self.voice(&pcm, 2, sound_rate * 2);
        defer in.release();
        try check("SetInputMediaType for sound", self.writer.?.call(writer_set_input, .{ self.sound_stream, in, @as(?*Object, null) }), error.NoEncoder);
    }
    fn voice(self: *const Movie, subtype: *const Guid, block: u32, bytes_a_second: u32) Error!*Object {
        var made: ?*Object = null;
        try check("MFCreateMediaType", self.f.MFCreateMediaType(&made), error.NoEncoder);
        const t = made.?;
        errdefer t.release();
        try check("major type", t.call(set_guid, .{ &keys.major, &audio }), error.NoEncoder);
        try check("subtype", t.call(set_guid, .{ &keys.subtype, subtype }), error.NoEncoder);
        for ([_]struct { *const Guid, u32 }{ .{ &keys.voices, 1 }, .{ &keys.samples, sound_rate }, .{ &keys.depth, 16 }, .{ &keys.block, block }, .{ &keys.bytes, bytes_a_second } }) |x| {
            try check("sound", t.call(set_uint32, .{ x[0], x[1] }), error.NoEncoder);
        }
        return t;
    }
    /// The sound up to sample `until`.
    fn speak(self: *Movie, until: usize) Error!void {
        const end: usize = @min(until, self.sound.len);
        while (self.sent < end) {
            const part = self.sound[self.sent..@min(end, self.sent + 4096)];
            const from = place(self.sent);
            const sample = try self.sampleOf(@intCast(part.len * 2), from, place(self.sent + part.len) - from, .{ .sound = part });
            defer sample.release();
            try check("WriteSample for sound", self.writer.?.call(writer_write, .{ self.sound_stream, sample }), error.Unwritable);
            self.sent += part.len;
        }
    }
    fn place(sample: usize) i64 {
        return @divTrunc(@as(i64, @intCast(sample)) * 10_000_000, sound_rate);
    }
    fn close(self: *Movie) void {
        if (self.writer) |w| w.release();
        self.writer = null;
    }

    /// The next picture: [y][x][red, green, blue].
    pub fn add(self: *Movie, rgb: []const u8) Error!void {
        const pixels = @as(usize, self.wide) * self.high;
        std.debug.assert(rgb.len == pixels * 3);
        const from = self.when(self.frames);
        const sample = try self.sampleOf(@intCast(pixels * 3 / 2), from, self.when(self.frames + 1) - from, .{ .picture = rgb });
        defer sample.release();
        try check("WriteSample", self.writer.?.call(writer_write, .{ self.stream, sample }), error.Unwritable);
        self.frames += 1;
        try self.speak(@intCast(@as(u64, self.frames) * sound_rate / self.rate));
    }
    const What = union(enum) { picture: []const u8, sound: []const i16 };
    fn sampleOf(self: *const Movie, bytes: u32, from: i64, long: i64, what: What) Error!*Object {
        var buffer_: ?*Object = null;
        try check("MFCreateMemoryBuffer", self.f.MFCreateMemoryBuffer(bytes, &buffer_), error.NoEncoder);
        const buffer = buffer_.?;
        defer buffer.release();
        var memory: ?[*]u8 = null;
        try check("Lock", buffer.call(buffer_lock, .{ &memory, @as(?*u32, null), @as(?*u32, null) }), error.NoEncoder);
        switch (what) {
            .picture => |rgb| toNv12(rgb, self.wide, memory.?[0..bytes]),
            .sound => |x| @memcpy(memory.?[0..bytes], std.mem.sliceAsBytes(x)),
        }
        _ = buffer.call(buffer_unlock, .{});
        try check("SetCurrentLength", buffer.call(buffer_set_length, .{bytes}), error.NoEncoder);
        var sample_: ?*Object = null;
        try check("MFCreateSample", self.f.MFCreateSample(&sample_), error.NoEncoder);
        const sample = sample_.?;
        errdefer sample.release();
        try check("AddBuffer", sample.call(sample_add_buffer, .{buffer}), error.NoEncoder);
        try check("SetSampleTime", sample.call(sample_set_time, .{from}), error.NoEncoder);
        try check("SetSampleDuration", sample.call(sample_set_duration, .{long}), error.NoEncoder);
        return sample;
    }
    /// In units of 100 nanoseconds.
    fn when(self: *const Movie, frame: u32) i64 {
        return @divTrunc(@as(i64, frame) * 10_000_000, self.rate);
    }
    /// The file is whole after this.
    pub fn finish(self: *Movie) Error!void {
        defer self.close();
        try self.speak(self.sound.len);
        try check("Finalize", self.writer.?.call(writer_finalize, .{}), error.Unwritable);
    }
    /// The file is of no use.
    pub fn drop(self: *Movie) void {
        self.close();
    }
};

/// One plane of light, then the two of colour in turns, a quarter as large:
/// BT.709, 16 to 235.
pub fn toNv12(rgb: []const u8, wide: usize, out: []u8) void {
    const high = rgb.len / 3 / wide;
    toPlanes(rgb, wide, out.ptr, wide, out.ptr + wide * high, wide);
}
/// The same, where a line of light and one of colour begin so many bytes
/// after the one before.
pub fn toPlanes(rgb: []const u8, wide: usize, light: [*]u8, light_step: usize, colour: [*]u8, colour_step: usize) void {
    const high = rgb.len / 3 / wide;
    // Whole numbers of 1 / 65536.
    for (0..high) |y| for (light[y * light_step ..][0..wide], 0..) |*to, x| {
        const p = rgb[(y * wide + x) * 3 ..][0..3];
        to.* = @intCast((11966 * @as(u32, p[0]) + 40254 * @as(u32, p[1]) + 4064 * @as(u32, p[2]) + (16 << 16) + (1 << 15)) >> 16);
    };
    for (0..high / 2) |y| for (0..wide / 2) |x| {
        var s: [3]i32 = @splat(0);
        for ([_]usize{ 0, 1, wide, wide + 1 }) |o| for (&s, rgb[(2 * y * wide + 2 * x + o) * 3 ..][0..3]) |*to, v| {
            to.* += v;
        };
        colour[y * colour_step + 2 * x] = @intCast((-6596 * s[0] - 22189 * s[1] + 28785 * s[2] + (512 << 16) + (1 << 17)) >> 18);
        colour[y * colour_step + 2 * x + 1] = @intCast((28785 * s[0] - 26145 * s[1] - 2640 * s[2] + (512 << 16) + (1 << 17)) >> 18);
    };
}

test "colours of a film" {
    const Case = struct { [3]u8, [3]u8 };
    for ([_]Case{
        .{ .{ 0, 0, 0 }, .{ 16, 128, 128 } },
        .{ .{ 255, 255, 255 }, .{ 235, 128, 128 } },
        .{ .{ 255, 0, 0 }, .{ 63, 102, 240 } },
        .{ .{ 0, 255, 0 }, .{ 173, 42, 26 } },
        .{ .{ 0, 0, 255 }, .{ 32, 240, 118 } },
    }) |c| {
        const rgb = c[0] ** 4;
        var out: [6]u8 = undefined;
        toNv12(&rgb, 2, &out);
        try std.testing.expectEqualSlices(u8, &(@as([4]u8, @splat(c[1][0])) ++ c[1][1..3].*), &out);
    }
}
