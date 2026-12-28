//! MP3 and FLAC files as samples of 16 bits, a piece at a time: the caller
//! brings the bytes from where they are, and a file of any length takes the
//! same memory. What an encoder put before and behind the sound is left out;
//! a part that is broken is passed over; a part at another rate is brought to
//! the rate of the beginning.
//!
//! Other forms are told apart (`kindOf`), not read. No allocator.
const std = @import("std");
const mp3 = @import("mp3_read");
const flac = @import("flac_read");

pub const Error = error{
    /// Neither MP3 nor FLAC, or at a rate that nobody uses.
    NotKnown,
    /// More of it is broken than not.
    Broken,
    /// The caller could not read its bytes.
    Failed,
};

pub const Source = struct {
    context: *anyopaque,
    size: u64,
    /// Fills `out` from byte `at` on; how many bytes, 0: it can not.
    read: *const fn (context: *anyopaque, at: u64, out: []u8) usize,
};

pub const Kind = enum { none, wave, mp3, flac, aac, mp4, ogg, asf, matroska };
/// By the first bytes, a tag before them left out. MP3 is not found so.
pub fn kindOf(b: []const u8) Kind {
    if (b.len < 12) return .none;
    if (std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WAVE")) return .wave;
    if (std.mem.eql(u8, b[0..4], "fLaC")) return .flac;
    if (std.mem.eql(u8, b[0..4], "OggS")) return .ogg;
    if (std.mem.eql(u8, b[4..8], "ftyp")) return .mp4;
    if (std.mem.eql(u8, b[0..8], "\x30\x26\xB2\x75\x8E\x66\xCF\x11")) return .asf;
    if (std.mem.eql(u8, b[0..4], "\x1A\x45\xDF\xA3")) return .matroska;
    if (b[0] == 0xFF and b[1] & 0xF6 == 0xF0) return .aac;
    return .none;
}
/// Whether a piece of a file says that it is locked for one player only:
/// what shops sold in MP4 (FairPlay, Audible) and Windows Media.
pub fn isLocked(kind: Kind, b: []const u8) bool {
    const marks: []const []const u8 = switch (kind) {
        .mp4 => &.{ "ftypM4P ", "ftypaax ", "ftypaaxc", "drms", "aavd", "enca", "pssh" },
        .asf => &.{
            // The objects "content encryption" and its extended form
            "\xFB\xB3\x11\x22\x23\xBD\xD2\x11\xB4\xB7\x00\xA0\xC9\x55\xFC\x6E",
            "\x14\xE6\x8A\x29\x22\x26\x17\x4C\xB9\x35\xDA\xE0\x7E\xE9\x28\x9C",
        },
        else => &.{},
    };
    for (marks) |m| if (std.mem.find(u8, b, m) != null) return true;
    return false;
}

/// The longest frame of FLAC and some more.
pub const window = 5 << 19;
const piece = 1 << 18;
/// Samples of a channel that `Bend` may have made and nobody took yet.
pub const room = 1 << 17;

/// About 8 MB; keep it static.
pub const Reader = struct {
    from: Source,
    kind: enum { mp3, flac },
    rate: u32,
    /// 1 or 2.
    channels: u32,

    // Bytes `at` to `have` of `win` are the next ones; `win` begins at `win_at`.
    win: [window]u8,
    win_at: u64,
    have: usize,
    at: usize,
    /// Bytes that were sound, and those that made no sense.
    used: u64,
    lost: u64,
    frames: u64,
    over: bool,

    /// Samples from `first` to `n` wait. The last `tail` of the file are not
    /// sound, nor are the next `skip`.
    pcm: [2][room]f32,
    first: usize,
    n: usize,
    tail: usize,
    skip: usize,

    mp3: mp3.Decoder,
    out: [2][mp3.most]f32,
    /// False: the last bytes were no frame, so one alone may be chance.
    sure: bool,
    bend: Bend,

    info: flac.Info,
    samples: flac.Samples,

    pub fn open(r: *Reader, from: Source) Error!void {
        r.from = from;
        r.win_at = 0;
        r.have = 0;
        r.at = 0;
        r.used = 0;
        r.lost = 0;
        r.frames = 0;
        r.over = false;
        r.first = 0;
        r.n = 0;
        r.tail = 0;
        r.skip = 0;
        r.sure = true;
        r.bend.from = 0;
        while (true) {
            try r.fill(12);
            const n = mp3.tagSize(r.rest());
            if (n == 0) break;
            r.jump(n);
        }
        switch (kindOf(r.rest())) {
            .flac => return r.openFlac(),
            .none => {},
            else => return error.NotKnown,
        }
        try r.fill(piece + 4096);
        const s = mp3.Start.find(r.rest(), r.atEnd()) orelse return error.NotKnown;
        r.kind = .mp3;
        r.rate = s.head.rate;
        r.channels = s.head.channels;
        if (s.gap) |g| {
            // (the decoder itself is 529 samples late)
            r.skip = g[0] + 529;
            r.tail = g[1] -| 529;
        }
        r.jump(s.at);
        r.mp3.init();
    }
    fn openFlac(r: *Reader) Error!void {
        r.jump(4);
        var known = false;
        while (true) {
            try r.fill(4 + flac.Info.size);
            const b = r.rest();
            if (b.len < 4) return error.Broken;
            const long: usize = std.mem.readInt(u24, b[1..4], .big);
            const last = b[0] & 0x80 != 0;
            if (b[0] & 0x7F == 0 and long >= flac.Info.size and b.len >= 4 + flac.Info.size) {
                r.info = flac.Info.read(b[4..][0..flac.Info.size]) orelse return error.Broken;
                known = true;
            }
            r.jump(4 + long);
            if (last) break;
        }
        if (!known) return error.Broken;
        if (r.info.rate < 4000 or r.info.rate > 384_000) return error.NotKnown;
        r.kind = .flac;
        r.rate = r.info.rate;
        r.channels = @min(2, r.info.channels);
    }

    /// The next samples, whole ones of all channels; 0: that was all.
    pub fn read(r: *Reader, out: []i16) Error!usize {
        while (r.n - r.first <= r.tail and !r.over) {
            if (r.first != 0) {
                for (&r.pcm) |*p| std.mem.copyForwards(f32, p[0 .. r.n - r.first], p[r.first..r.n]);
                r.n -= r.first;
                r.first = 0;
            }
            if (try (if (r.kind == .mp3) r.moreMp3() else r.moreFlac())) continue;
            r.over = true;
            if (r.bend.from != 0) r.bend.end(&r.pcm, &r.n);
            if (r.frames == 0 or r.lost > r.used) return error.Broken;
        }
        const n = @min((r.n - r.first) -| r.tail, out.len / r.channels);
        for (0..r.channels) |c| for (r.pcm[c][r.first..][0..n], 0..) |v, i| {
            out[i * r.channels + c] = @intFromFloat(@round(std.math.clamp(v * 32768, -32768, 32767)));
        };
        r.first += n;
        return n * r.channels;
    }
    /// How much of the file has been read, in thousandths.
    pub fn share(r: *const Reader) u32 {
        return @intCast(@min(1000, (r.win_at + r.at) * 1000 / @max(1, r.from.size)));
    }

    // ── Bytes ──

    fn rest(r: *const Reader) []const u8 {
        return r.win[r.at..r.have];
    }
    fn atEnd(r: *const Reader) bool {
        return r.win_at + r.have >= r.from.size;
    }
    /// At least `need` bytes, or all that are left.
    fn fill(r: *Reader, need: usize) Error!void {
        if (r.have - r.at >= need or r.atEnd()) return;
        std.mem.copyForwards(u8, r.win[0 .. r.have - r.at], r.win[r.at..r.have]);
        r.win_at += r.at;
        r.have -= r.at;
        r.at = 0;
        const to: usize = @intCast(@min(window, need + piece, r.from.size - r.win_at));
        while (r.have < to) {
            const n = r.from.read(r.from.context, r.win_at + r.have, r.win[r.have..to]);
            if (n == 0) return error.Failed;
            r.have += n;
        }
    }
    fn jump(r: *Reader, n: usize) void {
        if (n <= r.have - r.at) {
            r.at += n;
            return;
        }
        r.win_at = @min(r.from.size, r.win_at + r.at + n);
        r.have = 0;
        r.at = 0;
    }
    fn lose(r: *Reader, n: usize) void {
        r.at += n;
        r.lost += n;
        r.sure = false;
    }

    // ── Frames ──

    /// One more frame. False: there is none.
    fn moreMp3(r: *Reader) Error!bool {
        while (true) {
            try r.fill(4096);
            const b = r.rest();
            if (b.len < 4) return false;
            const h = mp3.head(b) orelse {
                // Tags stand between files that were put together, and behind.
                const tag = mp3.tagSize(b);
                if (tag != 0) {
                    r.jump(tag);
                } else if (b.len >= 32 and std.mem.startsWith(u8, b, "APETAGEX")) {
                    r.jump(@as(usize, std.mem.readInt(u32, b[12..16], .little)) + 32);
                } else if (b.len == 128 and std.mem.startsWith(u8, b, "TAG")) {
                    r.jump(128);
                } else r.lose(1);
                continue;
            };
            // (the end of a file is often cut off)
            if (h.size > b.len + 4) {
                if (r.sure) return false;
                r.lose(1);
                continue;
            }
            const size = @min(h.size, b.len);
            if (!r.sure and size != b.len and mp3.head(b[size..]) == null) {
                r.lose(1);
                continue;
            }
            r.sure = true;
            const n = r.mp3.frame(b[0..size], &r.out);
            r.at += size;
            r.used += size;
            r.frames += 1;
            // One channel is in both rows; two become one by their mean.
            if (r.channels == 1 and h.channels == 2) for (r.out[0][0..n], r.out[1][0..n]) |*x, y| {
                x.* = (x.* + y) / 2;
            };
            if (h.rate != r.rate) {
                if (r.bend.from != h.rate) {
                    if (r.bend.from != 0) r.bend.end(&r.pcm, &r.n);
                    r.bend.begin(h.rate, r.rate);
                }
                r.bend.add(r.out[0][0..n], r.out[1][0..n], &r.pcm, &r.n);
                return true;
            }
            if (r.bend.from != 0) r.bend.end(&r.pcm, &r.n);
            const leave = @min(r.skip, n);
            r.skip -= leave;
            for (&r.pcm, &r.out) |*to, *x| @memcpy(to[r.n..][0 .. n - leave], x[leave..n]);
            r.n += n - leave;
            return true;
        }
    }
    fn moreFlac(r: *Reader) Error!bool {
        const need = @min(window, @max(r.info.longest(), 1 << 15));
        while (true) {
            try r.fill(need);
            const b = r.rest();
            if (b.len < 2) return false;
            const f = flac.frame(b, &r.info, &r.samples) catch {
                // On to the next place where one begins
                r.lose(1);
                while (true) {
                    const i = std.mem.findScalar(u8, r.rest(), 0xFF) orelse r.rest().len;
                    r.lose(i);
                    try r.fill(64);
                    if (r.rest().len < 2) return false;
                    if (flac.begins(r.rest(), &r.info)) break;
                    r.lose(1);
                }
                continue;
            };
            r.at += f.size;
            r.used += f.size;
            r.frames += 1;
            r.sure = true;
            const scale = 1 / @as(f32, @floatFromInt(@as(u64, 1) << @as(u6, @intCast(f.bits - 1))));
            for (0..r.channels) |c| {
                const to = r.pcm[c][r.n..][0..f.n];
                if (f.channels <= 2) {
                    for (to, r.samples[@min(c, f.channels - 1)][0..f.n]) |*x, v| x.* = @as(f32, @floatFromInt(v)) * scale;
                    continue;
                }
                // Many as two: its own side, the middle, and what is behind it.
                const middle: ?usize = if (f.channels == 4) null else 2;
                const behind: ?usize = switch (f.channels) {
                    4 => 2 + c,
                    5 => 3 + c,
                    7 => 5 + c,
                    6, 8 => 4 + c,
                    else => null,
                };
                for (to, 0..) |*x, i| {
                    var v: f32 = @floatFromInt(r.samples[c][i]);
                    if (middle) |k| v += 0.7 * @as(f32, @floatFromInt(r.samples[k][i]));
                    if (behind) |k| v += 0.7 * @as(f32, @floatFromInt(r.samples[k][i]));
                    x.* = v * scale / 2;
                }
            }
            r.n += f.n;
            return true;
        }
    }
};

/// Two rows of samples at another rate, piece after piece: a sinc of 16
/// crossings on each side under a Blackman window, a little narrower than
/// the lower rate allows, so that nothing folds back.
pub const Bend = struct {
    /// 0: not in use.
    from: u32,
    to: u32,
    half: usize,
    /// The first sample in `buf` is number `base`, `half` zeros counted in.
    buf: [2][4096]f32,
    have: usize,
    base: u64,
    fed: u64,
    made: u64,

    const reach = 16;

    pub fn begin(b: *Bend, from: u32, to: u32) void {
        b.from = from;
        b.to = to;
        b.half = reach * @max(1, (from + to - 1) / to);
        for (&b.buf) |*x| @memset(x[0..b.half], 0);
        b.have = b.half;
        b.base = 0;
        b.fed = 0;
        b.made = 0;
    }
    /// At most 1024 samples at once.
    pub fn add(b: *Bend, l: []const f32, r: []const f32, out: *[2][room]f32, n: *usize) void {
        @memcpy(b.buf[0][b.have..][0..l.len], l);
        @memcpy(b.buf[1][b.have..][0..r.len], r);
        b.have += l.len;
        b.fed += l.len;
        b.make(std.math.maxInt(u64), out, n);
    }
    pub fn end(b: *Bend, out: *[2][room]f32, n: *usize) void {
        for (&b.buf) |*x| @memset(x[b.have..][0 .. 2 * b.half], 0);
        b.have += 2 * b.half;
        b.make((b.fed * b.to + b.from - 1) / b.from, out, n);
        b.from = 0;
    }
    /// All that the samples are there for, up to number `limit`.
    fn make(b: *Bend, limit: u64, out: *[2][room]f32, n: *usize) void {
        const stretch = @max(1, @as(f64, @floatFromInt(b.from)) / @as(f64, @floatFromInt(b.to)));
        const cut = 0.95 / stretch;
        const half: f64 = @floatFromInt(b.half);
        while (b.made < limit) {
            const place = b.made * b.from;
            const first = place / b.to + 1;
            if (first + 2 * b.half > b.base + b.have) break;
            const part = @as(f64, @floatFromInt(place % b.to)) / @as(f64, @floatFromInt(b.to));
            const at: usize = @intCast(first - b.base);
            var sum: f64 = 0;
            var both = [2]f64{ 0, 0 };
            for (0..2 * b.half) |i| {
                const x = @as(f64, @floatFromInt(i)) - (half - 1) - part;
                const y = std.math.pi * cut * x;
                const z = std.math.pi * x / half;
                const w = (if (@abs(y) < 1e-9) 1 else @sin(y) / y) * (if (@abs(x) >= half) 0 else 0.42 + 0.5 * @cos(z) + 0.08 * @cos(2 * z));
                sum += w;
                for (&both, &b.buf) |*o, *q| o.* += w * q[at + i];
            }
            for (out, both) |*o, v| o[n.*] = @floatCast(v / sum);
            n.* += 1;
            b.made += 1;
        }
        const gone: usize = @intCast(@min(b.have, b.made * b.from / b.to + 1 - b.base));
        for (&b.buf) |*x| std.mem.copyForwards(f32, x[0 .. b.have - gone], x[gone..b.have]);
        b.have -= gone;
        b.base += gone;
    }
};

const t = std.testing;
const T = struct {
    var r: Reader = undefined;
    var all: [1 << 17]i16 = undefined;
    var file: [1 << 16]u8 = undefined;

    const Bytes = struct {
        b: []const u8,
        fn read(raw: *anyopaque, at: u64, out: []u8) usize {
            const x: *Bytes = @ptrCast(@alignCast(raw));
            // (a disk gives less than was asked for now and then)
            const n = @min(out.len, x.b.len - @as(usize, @intCast(at)), 1000);
            @memcpy(out[0..n], x.b[@intCast(at)..][0..n]);
            return n;
        }
    };
    /// All samples, asked for in pieces that fit nothing.
    fn take(b: []const u8) Error![]const i16 {
        var x: Bytes = .{ .b = b };
        try r.open(.{ .context = &x, .size = b.len, .read = &Bytes.read });
        var n: usize = 0;
        while (true) {
            const k = try r.read(all[n..][0..@min(777, all.len - n)]);
            if (k == 0) return all[0..n];
            n += k;
        }
    }
    /// How far samples are from a tone that begins at 0, the worst of them.
    fn off(x: []const i16, step: usize, from: usize, to: usize, loud: f64, hz: f64, rate: f64) f64 {
        var worst: f64 = 0;
        for (from..to) |i| worst = @max(worst, @abs(@as(f64, @floatFromInt(x[i * step])) / 32768 - loud * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate)));
        return worst;
    }
};

test "an MP3 has its own length and begins where the sound begins" {
    // 0.4 s at 44100 Hz with a tag, in two channels, at a rate of bits that varies
    const x = try T.take(@embedFile("testdata/vbr.mp3"));
    try t.expect(T.r.rate == 44100 and T.r.channels == 2);
    try t.expectEqual(2 * 17640, x.len);
    try t.expect(T.off(x, 2, 1000, 16000, 0.5, 440, 44100) < 0.06);
    try t.expect(T.off(x[1..], 2, 1000, 16000, 0.25, 660, 44100) < 0.06);
    try t.expectEqual(1000, T.r.share());
    // One channel at 22050 Hz, 3 s
    try t.expectEqual(3 * 22050, (try T.take(@embedFile("testdata/note.mp3"))).len);
    try t.expect(T.r.rate == 22050 and T.r.channels == 1);
}
test "tags and rubbish between, behind and before it" {
    const b = @embedFile("testdata/vbr.mp3");
    const want = (try T.take(b)).len;
    // A second tag before, longer than a piece is, and an old one behind
    const big = 40_000;
    @memset(&T.file, 0);
    T.file[0..10].* = .{ 'I', 'D', '3', 4, 0, 0, 0, big >> 14, (big >> 7) & 127, big & 127 };
    @memcpy(T.file[10 + big ..][0..b.len], b);
    @memcpy(T.file[10 + big + b.len ..][0..3], "TAG");
    try t.expectEqual(want, (try T.take(T.file[0 .. 10 + big + b.len + 128])).len);
    // Two files, one behind the other: nothing between them is lost
    @memcpy(T.file[0..b.len], b);
    @memcpy(T.file[b.len..][0..b.len], b);
    try t.expect((try T.take(T.file[0 .. 2 * b.len])).len > 2 * want);
}
test "a part at half the rate keeps its length and its tone" {
    // 0.5 s at 44100 Hz, then 0.5 s at 22050 Hz: both of 440 Hz
    const x = try T.take(@embedFile("testdata/rates.mp3"));
    try t.expectEqual(44100, T.r.rate);
    try t.expect(x.len > 44100 and x.len < 44100 + 9000);
    // By how often it crosses zero in 0.2 s of the second part
    var n: usize = 0;
    for (x[30_000 .. 30_000 + 8820], x[30_001 .. 30_001 + 8820]) |a, b| n += @intFromBool((a < 0) != (b < 0));
    try t.expect(n >= 174 and n <= 178);
}
test "FLAC, and what is neither" {
    const b = @embedFile("testdata/tone.flac");
    const x = try T.take(b);
    try t.expect(T.r.rate == 16000 and T.r.channels == 1 and x.len == 6400);
    try t.expect(T.off(x, 1, 0, 6400, 0.5, 440, 16000) < 2.0 / 32768.0);
    // A broken frame costs itself only
    @memcpy(T.file[0..b.len], b);
    // (in the second of six; much of the file is room for tags)
    T.file[9000] ^= 0x55;
    const y = try T.take(T.file[0..b.len]);
    try t.expect(y.len < 6400 and y.len >= 1000);
    try t.expectError(error.NotKnown, T.take("RIFF\x00\x00\x00\x00WAVEfmt "));
    try t.expectError(error.NotKnown, T.take("this is not music" ** 100));
    try t.expectError(error.NotKnown, T.take(""));
    try t.expectError(error.Broken, T.take(b[0..60]));
    try t.expectEqual(Kind.mp4, kindOf("\x00\x00\x00\x20ftypM4A \x00\x00"));
    try t.expect(isLocked(.mp4, "\x00\x00\x00\x20ftypM4P \x00\x00") and !isLocked(.mp4, "\x00\x00\x00\x20ftypM4A \x00\x00") and !isLocked(.ogg, "drms"));
}
test "whatever is in a file, it ends" {
    var rand = std.Random.DefaultPrng.init(11);
    for ([_][]const u8{ @embedFile("testdata/vbr.mp3"), @embedFile("testdata/rates.mp3"), @embedFile("testdata/tone.flac") }) |b| for (0..40) |k| {
        @memcpy(T.file[0..b.len], b);
        for (0..k * 4 + 1) |_| T.file[rand.random().uintLessThan(usize, b.len)] = rand.random().int(u8);
        _ = T.take(T.file[0 .. b.len - k * 9]) catch continue;
    };
}
