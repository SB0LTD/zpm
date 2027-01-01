//! Films on a Mac, with AVFoundation: a `Writer` for MP4 files with H.264 and
//! AAC, and a `Reader` for the pictures of a file. Both for one thread at a
//! time. What they are made for are mp4_mac.sig, and movie_mac.sig and
//! reel_mac.sig of the film engine.
//!
//! Names and numbers are those of CMTime.h, CMSampleBuffer.h, CVPixelBuffer.h,
//! AVAssetWriter.h and AVAssetReader.h. Settings that AVFoundation does not
//! know end the program, so the writer is asked before whether it takes them.
const std = @import("std");
const objc = @import("objc.sig");
const Id = objc.Id;

pub const Error = error{
    /// This macOS can not do it at all, or not with this size or sound.
    NoCodec,
    Failed,
};
/// What failed last, for the log.
pub var trouble: []const u8 = "";
var trouble_room: [300]u8 = undefined;

/// (CMTime)
pub const Time = extern struct {
    value: i64 = 0,
    scale: i32 = 1,
    /// 1: it is a time at all.
    flags: u32 = 1,
    epoch: i64 = 0,

    /// In parts of a second of which there are `per`; null for none.
    pub fn in(t: Time, per: i64) ?i64 {
        // (4, 8, 16: without an end, and not known)
        if (t.flags & 1 == 0 or t.flags & 0x1c != 0 or t.scale <= 0) return null;
        const x = @divFloor(@as(i128, t.value) * per + @divTrunc(t.scale, 2), t.scale);
        return std.math.cast(i64, x);
    }
};

fn fun(comptime F: type, comptime name: [:0]const u8) F {
    return objc.symbol(F, name) orelse @panic("macOS has no " ++ name);
}
fn release(x: Id) void {
    if (x) |p| fun(*const fn (*anyopaque) callconv(.c) void, "CFRelease")(p);
}
fn ready() bool {
    return objc.framework("CoreFoundation") and objc.framework("Foundation") and objc.framework("CoreVideo") and
        objc.framework("CoreMedia") and objc.framework("AVFoundation") and
        objc.class("AVAssetWriter") != null and objc.class("AVAssetReader") != null;
}
fn number(x: i64) Id {
    return objc.send(Id, objc.class("NSNumber"), "numberWithLongLong:", .{x});
}
fn dictionary() Id {
    return objc.send(Id, objc.class("NSMutableDictionary"), "dictionary", .{});
}
fn put(to: Id, key: Id, value: Id) void {
    // (a null would end the program)
    if (key != null and value != null) objc.send(void, to, "setObject:forKey:", .{ value, key });
}
fn fileUrl(path: []const u8) Id {
    return objc.send(Id, objc.class("NSURL"), "fileURLWithPath:", .{objc.string(path) orelse return null});
}
fn say(what: []const u8, of: Id) void {
    var words: [240]u8 = undefined;
    const why = objc.utf8(objc.send(Id, objc.send(Id, of, "error", .{}), "description", .{}), &words) orelse "";
    trouble = std.fmt.bufPrint(&trouble_room, "{s} {s}", .{ what, why }) catch what;
}
pub fn nowMs() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}
/// Milliseconds.
fn sleep(ms: c_int) void {
    var none: [1]std.c.pollfd = .{.{ .fd = -1, .events = 0, .revents = 0 }};
    _ = std.c.poll(&none, 0, ms);
}

/// '420v': light, then both colours in turns, 16 to 235.
const two_planes = 0x34323076;
/// 'BGRA'
const four_bytes = 0x42475241;

/// A picture that is to be filled: a plane of light, and one of blue and red
/// in turns with half the lines. `step` is from one line to the next.
pub const Canvas = struct {
    buffer: Id,
    light: [*]u8,
    light_step: usize,
    colour: [*]u8,
    colour_step: usize,
};

pub const Writer = struct {
    writer: Id = null,
    pictures: Id = null,
    /// Hands the pictures over.
    desk: Id = null,
    wishes: Id = null,
    sound: Id = null,
    /// What the samples are.
    form: Id = null,
    w: u32 = 0,
    h: u32 = 0,
    channels: u32 = 0,
    rate: u32 = 0,
    samples: u64 = 0,

    pub const Sound = struct { rate: u32, channels: u32, bits_a_second: u32 };

    /// Sides are even. A file of this name must not be there.
    pub fn open(f: *Writer, path: []const u8, w: u32, h: u32, bits_a_second: u32, ticks: i32, heard: ?Sound) Error!void {
        f.* = .{ .w = w, .h = h };
        if (!ready()) {
            trouble = "no AVFoundation";
            return error.NoCodec;
        }
        const pool = objc.Pool.open();
        defer pool.close();
        errdefer f.close();
        const made = objc.send(Id, objc.class("AVAssetWriter"), "alloc", .{});
        f.writer = objc.send(Id, made, "initWithURL:fileType:error:", .{ fileUrl(path), objc.constant("AVFileTypeMPEG4"), @as(?*Id, null) }) orelse {
            trouble = "the file can not be made";
            return error.Failed;
        };

        const how = dictionary();
        put(how, objc.constant("AVVideoAverageBitRateKey"), number(bits_a_second));
        put(how, objc.constant("AVVideoProfileLevelKey"), objc.constant("AVVideoProfileLevelH264HighAutoLevel"));
        const colours = dictionary();
        put(colours, objc.constant("AVVideoColorPrimariesKey"), objc.constant("AVVideoColorPrimaries_ITU_R_709_2"));
        put(colours, objc.constant("AVVideoTransferFunctionKey"), objc.constant("AVVideoTransferFunction_ITU_R_709_2"));
        put(colours, objc.constant("AVVideoYCbCrMatrixKey"), objc.constant("AVVideoYCbCrMatrix_ITU_R_709_2"));
        const want = dictionary();
        // (AVVideoCodecTypeH264)
        put(want, objc.constant("AVVideoCodecKey"), objc.string("avc1"));
        put(want, objc.constant("AVVideoWidthKey"), number(w));
        put(want, objc.constant("AVVideoHeightKey"), number(h));
        put(want, objc.constant("AVVideoCompressionPropertiesKey"), how);
        put(want, objc.constant("AVVideoColorPropertiesKey"), colours);
        f.pictures = try f.input("AVMediaTypeVideo", want);
        // Times are kept as exactly as they are given.
        objc.send(void, f.pictures, "setMediaTimeScale:", .{ticks});

        // (the pixel buffers that the encoder takes without a copy)
        const form = dictionary();
        put(form, objc.constant("kCVPixelBufferPixelFormatTypeKey"), number(two_planes));
        put(form, objc.constant("kCVPixelBufferWidthKey"), number(w));
        put(form, objc.constant("kCVPixelBufferHeightKey"), number(h));
        put(form, objc.constant("kCVPixelBufferIOSurfacePropertiesKey"), dictionary());
        f.wishes = objc.send(Id, form, "retain", .{});
        const desk = objc.send(Id, objc.class("AVAssetWriterInputPixelBufferAdaptor"), "alloc", .{});
        f.desk = objc.send(Id, desk, "initWithAssetWriterInput:sourcePixelBufferAttributes:", .{ f.pictures, form }) orelse return error.NoCodec;

        if (heard) |s| try f.openSound(s);
        if (objc.send(objc.Bool, f.writer, "startWriting", .{}) == 0) {
            say("startWriting", f.writer);
            return error.Failed;
        }
        objc.send(void, f.writer, "startSessionAtSourceTime:", .{Time{}});
    }
    fn input(f: *Writer, comptime kind: [:0]const u8, want: Id) Error!Id {
        const of = objc.constant(kind);
        if (objc.send(objc.Bool, f.writer, "canApplyOutputSettings:forMediaType:", .{ want, of }) == 0) {
            trouble = "the encoder does not take " ++ kind;
            return error.NoCodec;
        }
        const made = objc.send(Id, objc.class("AVAssetWriterInput"), "alloc", .{});
        const in = objc.send(Id, made, "initWithMediaType:outputSettings:", .{ of, want }) orelse return error.NoCodec;
        // (the writer holds it from here on, and we too)
        if (objc.send(objc.Bool, f.writer, "canAddInput:", .{in}) == 0) {
            objc.send(void, in, "release", .{});
            trouble = "the writer does not take " ++ kind;
            return error.NoCodec;
        }
        // Without this the writer holds one kind back until it has enough of
        // the other, and both would wait for ever.
        if (std.c.getenv("FILM_AS_BEFORE") == null) objc.send(void, in, "setExpectsMediaDataInRealTime:", .{@as(objc.Bool, 1)});
        objc.send(void, f.writer, "addInput:", .{in});
        return in;
    }
    fn openSound(f: *Writer, s: Sound) Error!void {
        f.rate = s.rate;
        f.channels = s.channels;
        const want = dictionary();
        put(want, objc.constant("AVFormatIDKey"), number(0x61616320)); // 'aac '
        put(want, objc.constant("AVSampleRateKey"), number(s.rate));
        put(want, objc.constant("AVNumberOfChannelsKey"), number(s.channels));
        put(want, objc.constant("AVEncoderBitRateKey"), number(s.bits_a_second));
        f.sound = try f.input("AVMediaTypeAudio", want);
        // (AudioStreamBasicDescription: 'lpcm', signed and packed)
        const Form = extern struct { rate: f64, id: u32 = 0x6c70636d, flags: u32 = 4 | 8, packet_bytes: u32, packet_frames: u32 = 1, frame_bytes: u32, channels: u32, bits: u32 = 16, reserved: u32 = 0 };
        const is: Form = .{ .rate = @floatFromInt(s.rate), .packet_bytes = s.channels * 2, .frame_bytes = s.channels * 2, .channels = s.channels };
        const make = fun(*const fn (Id, *const Form, usize, ?*const anyopaque, usize, ?*const anyopaque, Id, *Id) callconv(.c) i32, "CMAudioFormatDescriptionCreate");
        if (make(null, &is, 0, null, 0, null, null, &f.form) != 0) return error.NoCodec;
    }

    /// An empty picture. It goes back with `add` or `forget`.
    pub fn canvas(f: *Writer) Error!Canvas {
        const pool = objc.Pool.open();
        defer pool.close();
        var b: Id = null;
        // Buffers are used again and again, when the writer has some.
        if (objc.send(Id, f.desk, "pixelBufferPool", .{})) |from| {
            _ = fun(*const fn (Id, Id, *Id) callconv(.c) i32, "CVPixelBufferPoolCreatePixelBuffer")(null, from, &b);
        }
        if (b == null) {
            const make = fun(*const fn (Id, usize, usize, u32, Id, *Id) callconv(.c) i32, "CVPixelBufferCreate");
            if (make(null, f.w, f.h, two_planes, f.wishes, &b) != 0 or b == null) {
                trouble = "no pixel buffer";
                return error.Failed;
            }
        }
        errdefer release(b);
        const mark = fun(*const fn (Id, Id, Id, u32) callconv(.c) void, "CVBufferSetAttachment");
        inline for (.{
            .{ "kCVImageBufferYCbCrMatrixKey", "kCVImageBufferYCbCrMatrix_ITU_R_709_2" },
            .{ "kCVImageBufferColorPrimariesKey", "kCVImageBufferColorPrimaries_ITU_R_709_2" },
            .{ "kCVImageBufferTransferFunctionKey", "kCVImageBufferTransferFunction_ITU_R_709_2" },
        }) |x| mark(b, objc.constant(x[0]), objc.constant(x[1]), 1);
        if (fun(*const fn (Id, u64) callconv(.c) i32, "CVPixelBufferLockBaseAddress")(b, 0) != 0) return error.Failed;
        const plane = fun(*const fn (Id, usize) callconv(.c) ?[*]u8, "CVPixelBufferGetBaseAddressOfPlane");
        const step = fun(*const fn (Id, usize) callconv(.c) usize, "CVPixelBufferGetBytesPerRowOfPlane");
        return .{
            .buffer = b,
            .light = plane(b, 0) orelse return error.Failed,
            .light_step = step(b, 0),
            .colour = plane(b, 1) orelse return error.Failed,
            .colour_step = step(b, 1),
        };
    }
    fn closeCanvas(c: Canvas) void {
        _ = fun(*const fn (Id, u64) callconv(.c) i32, "CVPixelBufferUnlockBaseAddress")(c.buffer, 0);
    }
    pub fn forget(c: Canvas) void {
        closeCanvas(c);
        release(c.buffer);
    }
    /// It is seen from `at` until the next one.
    pub fn add(f: *Writer, c: Canvas, at: Time) Error!void {
        closeCanvas(c);
        defer release(c.buffer);
        const pool = objc.Pool.open();
        defer pool.close();
        try f.wait(f.pictures);
        if (objc.send(objc.Bool, f.desk, "appendPixelBuffer:withPresentationTime:", .{ c.buffer, at }) != 0) return;
        say("a picture:", f.writer);
        return error.Failed;
    }
    /// The next samples, of all channels in turn.
    pub fn speak(f: *Writer, list: []const i16) Error!void {
        const n = list.len / @max(1, f.channels);
        if (n == 0 or f.sound == null) return;
        const pool = objc.Pool.open();
        defer pool.close();
        const bytes = n * f.channels * 2;
        var block: Id = null;
        const now = 1; // (kCMBlockBufferAssureMemoryNowFlag)
        const make = fun(*const fn (Id, ?*anyopaque, usize, Id, ?*const anyopaque, usize, usize, u32, *Id) callconv(.c) i32, "CMBlockBufferCreateWithMemoryBlock");
        if (make(null, null, bytes, null, null, 0, bytes, now, &block) != 0) return error.Failed;
        defer release(block);
        if (fun(*const fn (*const anyopaque, Id, usize, usize) callconv(.c) i32, "CMBlockBufferReplaceDataBytes")(@ptrCast(list.ptr), block, 0, bytes) != 0) return error.Failed;
        var sample: Id = null;
        const wrap = fun(*const fn (Id, Id, Id, isize, Time, ?*const anyopaque, *Id) callconv(.c) i32, "CMAudioSampleBufferCreateReadyWithPacketDescriptions");
        if (wrap(null, block, f.form, @intCast(n), .{ .value = @intCast(f.samples), .scale = @intCast(f.rate) }, null, &sample) != 0) return error.Failed;
        defer release(sample);
        try f.wait(f.sound);
        if (objc.send(objc.Bool, f.sound, "appendSampleBuffer:", .{sample}) == 0) {
            say("sound:", f.writer);
            return error.Failed;
        }
        f.samples += n;
    }
    /// Until the writer takes more of this. It waits for the kind that is
    /// behind, so both have to go in side by side.
    fn wait(f: *Writer, in: Id) Error!void {
        for (0..60_000) |_| {
            if (objc.send(objc.Bool, in, "isReadyForMoreMediaData", .{}) != 0) return;
            // (AVAssetWriterStatus: 1 is writing)
            if (objc.send(isize, f.writer, "status", .{}) != 1) break;
            sleep(1);
        }
        say("the writer takes no more:", f.writer);
        return error.Failed;
    }
    /// There are no more pictures; sound may follow.
    pub fn lastPicture(f: *Writer) void {
        objc.send(void, f.pictures, "markAsFinished", .{});
    }
    /// The file is whole after this. `end`: when the last picture goes.
    pub fn finish(f: *Writer, end: Time) Error!void {
        defer f.close();
        const pool = objc.Pool.open();
        defer pool.close();
        if (f.sound) |s| objc.send(void, s, "markAsFinished", .{});
        // Sound that goes on for longer is not cut off.
        const heard: Time = .{ .value = @intCast(f.samples), .scale = @intCast(@max(1, f.rate)) };
        const micro = 1_000_000;
        objc.send(void, f.writer, "endSessionAtSourceTime:", .{if (f.sound != null and (heard.in(micro) orelse 0) > (end.in(micro) orelse 0)) heard else end});
        const S = struct {
            // (it is asked below whether it is done)
            fn done(_: *const objc.Block) callconv(.c) void {}
        };
        const block: objc.Block = .of(&S.done, "v8@?0", 0);
        objc.send(void, f.writer, "finishWritingWithCompletionHandler:", .{block.id()});
        while (objc.send(isize, f.writer, "status", .{}) == 1) sleep(2);
        // (2: completed)
        if (objc.send(isize, f.writer, "status", .{}) == 2) return;
        say("finishWriting", f.writer);
        return error.Failed;
    }
    /// Gives everything back, also half way; the file is then of no use.
    pub fn close(f: *Writer) void {
        if (f.writer != null) {
            const pool = objc.Pool.open();
            defer pool.close();
            if (objc.send(isize, f.writer, "status", .{}) == 1) objc.send(void, f.writer, "cancelWriting", .{});
            inline for (.{ "desk", "pictures", "sound", "wishes", "writer" }) |name| objc.send(void, @field(f, name), "release", .{});
            release(f.form);
        }
        f.* = .{};
    }
};

/// The pictures of a film in the order in which they are seen.
pub const Reader = struct {
    asset: Id = null,
    reader: Id = null,
    output: Id = null,
    /// Degrees to the right that they have to be turned.
    turn: u32 = 0,

    /// (CGAffineTransform)
    const Transform = extern struct { a: f64 = 1, b: f64 = 0, c: f64 = 0, d: f64 = 1, tx: f64 = 0, ty: f64 = 0 };

    /// One picture; it stays until `drop`.
    pub const Picture = struct {
        sample: *anyopaque,
        at: Time,

        fn image(p: Picture) Id {
            return fun(*const fn (Id) callconv(.c) Id, "CMSampleBufferGetImageBuffer")(p.sample);
        }
        pub fn width(p: Picture) usize {
            return fun(*const fn (Id) callconv(.c) usize, "CVPixelBufferGetWidth")(p.image());
        }
        pub fn height(p: Picture) usize {
            return fun(*const fn (Id) callconv(.c) usize, "CVPixelBufferGetHeight")(p.image());
        }
        pub fn drop(p: Picture) void {
            release(p.sample);
        }
        /// Blue, green, red and one more for each point; null when it can not
        /// be looked at. After it comes `leave`.
        pub fn look(p: Picture) ?struct { first: [*]const u8, step: usize } {
            const b = p.image();
            // (1: only to read)
            if (fun(*const fn (Id, u64) callconv(.c) i32, "CVPixelBufferLockBaseAddress")(b, 1) != 0) return null;
            const first = fun(*const fn (Id) callconv(.c) ?[*]const u8, "CVPixelBufferGetBaseAddress")(b) orelse {
                p.leave();
                return null;
            };
            return .{ .first = first, .step = fun(*const fn (Id) callconv(.c) usize, "CVPixelBufferGetBytesPerRow")(b) };
        }
        pub fn leave(p: Picture) void {
            _ = fun(*const fn (Id, u64) callconv(.c) i32, "CVPixelBufferUnlockBaseAddress")(p.image(), 1);
        }
    };

    pub fn open(r: *Reader, path: []const u8) Error!void {
        r.* = .{};
        if (!ready()) return error.NoCodec;
        const pool = objc.Pool.open();
        defer pool.close();
        errdefer r.close();
        const url = fileUrl(path) orelse return error.Failed;
        r.asset = objc.send(Id, objc.send(Id, objc.class("AVURLAsset"), "alloc", .{}), "initWithURL:options:", .{ url, null }) orelse return error.Failed;
        const all = objc.send(Id, r.asset, "tracksWithMediaType:", .{objc.constant("AVMediaTypeVideo")});
        const seen = objc.send(Id, all, "firstObject", .{}) orelse return error.Failed;
        const t = objc.send(Transform, seen, "preferredTransform", .{});
        r.turn = if (t.b > 0.5) 90 else if (t.b < -0.5) 270 else if (t.a < -0.5) 180 else 0;
        const want = dictionary();
        put(want, objc.constant("kCVPixelBufferPixelFormatTypeKey"), number(four_bytes));
        r.reader = objc.send(Id, objc.send(Id, objc.class("AVAssetReader"), "alloc", .{}), "initWithAsset:error:", .{ r.asset, @as(?*Id, null) }) orelse return error.Failed;
        r.output = objc.send(Id, objc.send(Id, objc.class("AVAssetReaderTrackOutput"), "alloc", .{}), "initWithTrack:outputSettings:", .{ seen, want }) orelse return error.Failed;
        objc.send(void, r.output, "setAlwaysCopiesSampleData:", .{@as(objc.Bool, 0)});
        if (objc.send(objc.Bool, r.reader, "canAddOutput:", .{r.output}) == 0) return error.Failed;
        objc.send(void, r.reader, "addOutput:", .{r.output});
        if (objc.send(objc.Bool, r.reader, "startReading", .{}) == 0) {
            say("startReading", r.reader);
            return error.Failed;
        }
    }
    /// Null: that was the last one.
    pub fn next(r: *Reader) Error!?Picture {
        const pool = objc.Pool.open();
        defer pool.close();
        while (true) {
            const sample = objc.send(Id, r.output, "copyNextSampleBuffer", .{}) orelse {
                // (AVAssetReaderStatus: 2 is completed)
                if (objc.send(isize, r.reader, "status", .{}) == 2) return null;
                say("a picture:", r.reader);
                return error.Failed;
            };
            const p: Picture = .{ .sample = sample, .at = fun(*const fn (Id) callconv(.c) Time, "CMSampleBufferGetPresentationTimeStamp")(sample) };
            // (a mark in between has no picture in it)
            if (p.image() != null) return p;
            p.drop();
        }
    }
    pub fn close(r: *Reader) void {
        if (r.asset != null) {
            const pool = objc.Pool.open();
            defer pool.close();
            objc.send(void, r.reader, "cancelReading", .{});
            objc.send(void, r.output, "release", .{});
            objc.send(void, r.reader, "release", .{});
            objc.send(void, r.asset, "release", .{});
        }
        r.* = .{};
    }
};

test "a time in other parts of a second" {
    try std.testing.expectEqual(5_000_000, (Time{ .value = 300, .scale = 600 }).in(10_000_000));
    try std.testing.expectEqual(null, (Time{ .flags = 0 }).in(1000));
    try std.testing.expectEqual(333, (Time{ .value = 1, .scale = 3 }).in(1000));
}
