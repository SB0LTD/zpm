//! FLAC to samples, written after RFC 9639. The caller finds the frames'
//! bytes and keeps the samples; nothing is remembered between two frames, so
//! a broken one costs only itself. No allocator, no platform.
const std = @import("std");

/// Samples of a channel that a frame holds at most, and its channels.
pub const max_block = 65535;
pub const max_channels = 8;

/// What the block STREAMINFO says of a file.
pub const Info = struct {
    max_block: u32,
    rate: u32,
    channels: u32,
    bits: u32,
    /// Samples of a channel; 0: not known.
    samples: u64,

    pub const size = 34;
    pub fn read(b: *const [size]u8) ?Info {
        const x = std.mem.readInt(u64, b[10..18], .big);
        const i: Info = .{
            .max_block = std.mem.readInt(u16, b[2..4], .big),
            .rate = @intCast(x >> 44),
            .channels = @as(u32, @intCast((x >> 41) & 7)) + 1,
            .bits = @as(u32, @intCast((x >> 36) & 31)) + 1,
            .samples = x & 0xF_FFFF_FFFF,
        };
        return if (i.rate == 0 or i.bits < 4 or i.max_block < 16) null else i;
    }
    /// Bytes of a frame that an encoder in its right mind would write: one
    /// that holds its samples as they are is no longer.
    pub fn longest(i: *const Info) usize {
        return @as(usize, i.max_block) * i.channels * (i.bits + 1) / 8 + 64;
    }
};

pub const Frame = struct {
    /// Bytes of it.
    size: usize,
    /// Samples of a channel.
    n: usize,
    rate: u32,
    channels: u32,
    bits: u32,
};
/// Samples of one frame, a row for each channel.
pub const Samples = [max_channels][max_block + 1]i64;

pub const Error = error{
    /// No frame begins here.
    NoFrame,
    /// It goes on behind the bytes that were given.
    Cut,
    /// One begins, but its sums or its codes are wrong.
    Broken,
};

/// Whether a frame's head begins `b`, by its sum too.
pub fn begins(b: []const u8, info: *const Info) bool {
    var s: Bits = .{ .b = b };
    _ = head(&s, info) catch return false;
    return true;
}
/// The frame at the beginning of `b`.
pub fn frame(b: []const u8, info: *const Info, out: *Samples) Error!Frame {
    var s: Bits = .{ .b = b };
    const h = try head(&s, info);
    for (0..h.f.channels) |c| {
        // The difference of two channels takes one bit more.
        const wide = h.f.bits + @intFromBool(switch (h.pair) {
            .none => false,
            .left_side, .mid_side => c == 1,
            .side_right => c == 0,
        });
        try channel(&s, wide, out[c][0..h.f.n]);
    }
    s.at = (s.at + 7) / 8 * 8;
    const end = s.at / 8;
    if (end + 2 > b.len) return error.Cut;
    if (sum16(b[0..end]) != std.mem.readInt(u16, b[end..][0..2], .big)) return error.Broken;
    const l = out[0][0..h.f.n];
    const r = out[1][0..h.f.n];
    switch (h.pair) {
        .none => {},
        .left_side => for (l, r) |a, *y| {
            y.* = a -% y.*;
        },
        .side_right => for (l, r) |*x, y| {
            x.* = x.* +% y;
        },
        .mid_side => for (l, r) |*x, *y| {
            const m = (x.* << 1) | (y.* & 1);
            const d = y.*;
            x.* = (m +% d) >> 1;
            y.* = (m -% d) >> 1;
        },
    }
    var f = h.f;
    f.size = end + 2;
    return f;
}

const Pair = enum { none, left_side, side_right, mid_side };
const Head = struct { f: Frame, pair: Pair };
fn head(s: *Bits, info: *const Info) Error!Head {
    if (s.b.len < 6) return if (s.b.len >= 2 and (s.b[0] != 0xFF or s.b[1] & 0xFE != 0xF8)) error.NoFrame else error.Cut;
    // (15 fixed bits, then whether frames or samples are counted)
    if (s.b[0] != 0xFF or s.b[1] & 0xFE != 0xF8) return error.NoFrame;
    s.at = 16;
    const block = s.get(4);
    const speed = s.get(4);
    const how: u32 = @intCast(s.get(4));
    const deep = s.get(3);
    if (s.get(1) != 0 or block == 0 or speed == 15 or how > 10 or deep == 3) return error.NoFrame;
    // The number of the frame, written like a character of UTF-8.
    const first = s.get(8);
    var more: usize = 0;
    if (first >= 0x80) {
        if (first < 0xC0 or first == 0xFF) return error.NoFrame;
        while ((first >> @as(u6, @intCast(6 - more))) & 1 != 0) more += 1;
        for (0..more) |_| if (s.get(8) & 0xC0 != 0x80) return if (s.over()) error.Cut else error.NoFrame;
    }
    const n: usize = @intCast(switch (block) {
        1 => 192,
        2...5 => @as(u64, 144) << @intCast(block),
        6 => s.get(8) + 1,
        7 => s.get(16) + 1,
        else => @as(u64, 256) << @intCast(block - 8),
    });
    const rate: u32 = @intCast(switch (speed) {
        0 => info.rate,
        12 => s.get(8) * 1000,
        13 => s.get(16),
        14 => s.get(16) * 10,
        else => ([_]u32{ 0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000 })[@intCast(speed)],
    });
    const end = s.at / 8;
    if (end + 1 > s.b.len) return error.Cut;
    if (sum8(s.b[0..end]) != s.get(8) or rate == 0 or n > max_block + 1) return error.NoFrame;
    return .{
        .f = .{
            .size = 0,
            .n = n,
            .rate = rate,
            .channels = if (how < 8) how + 1 else 2,
            .bits = if (deep == 0) info.bits else ([_]u32{ 0, 8, 12, 0, 16, 20, 24, 32 })[@intCast(deep)],
        },
        .pair = switch (how) {
            8 => .left_side,
            9 => .side_right,
            10 => .mid_side,
            else => .none,
        },
    };
}

fn channel(s: *Bits, wide: u32, out: []i64) Error!void {
    if (s.get(1) != 0) return if (s.over()) error.Cut else error.Broken;
    const kind: usize = @intCast(s.get(6));
    // Low bits that are zero in all of its samples.
    var lost: u32 = 0;
    if (s.get(1) != 0) lost = @intCast(try s.zeros() + 1);
    if (lost >= wide) return error.Broken;
    const bits = wide - lost;
    if (kind == 0) {
        @memset(out, s.signed(bits));
        if (s.over()) return error.Cut;
    } else if (kind == 1) {
        for (out) |*x| x.* = s.signed(bits);
        if (s.over()) return error.Cut;
    } else if (kind >= 8 and kind <= 12) {
        // The change of the change ... of the samples before.
        const order = kind - 8;
        const fixed = [5][4]i64{ .{ 0, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 2, -1, 0, 0 }, .{ 3, -3, 1, 0 }, .{ 4, -6, 4, -1 } };
        if (order > out.len) return error.Broken;
        for (out[0..order]) |*x| x.* = s.signed(bits);
        try rests(s, order, out);
        guess(out, fixed[order][0..order], 0);
    } else if (kind >= 32) {
        const order = kind - 31;
        if (order > out.len) return error.Broken;
        for (out[0..order]) |*x| x.* = s.signed(bits);
        const fine: u32 = @intCast(s.get(4) + 1);
        const shift = s.signed(5);
        if (fine == 16 or shift < 0) return if (s.over()) error.Cut else error.Broken;
        var k: [32]i64 = undefined;
        for (k[0..order]) |*x| x.* = s.signed(fine);
        try rests(s, order, out);
        guess(out, k[0..order], @intCast(shift));
    } else return if (s.over()) error.Cut else error.Broken;
    if (lost != 0) for (out) |*x| {
        x.* = x.* << @as(u6, @intCast(lost));
    };
}
/// What was guessed from the samples before, and how far it was off.
fn guess(out: []i64, k: []const i64, shift: u6) void {
    if (k.len == 0) return;
    for (k.len..out.len) |i| {
        var sum: i64 = 0;
        for (k, 1..) |a, j| sum +%= a *% out[i - j];
        out[i] +%= sum >> shift;
    }
}
/// The rests behind the first `order` samples (Rice codes in parts).
fn rests(s: *Bits, order: usize, out: []i64) Error!void {
    const long = s.get(2);
    if (long > 1) return if (s.over()) error.Cut else error.Broken;
    const width: u32 = if (long == 1) 5 else 4;
    const parts = @as(usize, 1) << @as(u6, @intCast(s.get(4)));
    const each = out.len / parts;
    if (each * parts != out.len or each < order) return error.Broken;
    var i = order;
    for (0..parts) |p| {
        const end = (p + 1) * each;
        const k: u32 = @intCast(s.get(width));
        if (k == (@as(u32, 1) << @as(u5, @intCast(width))) - 1) {
            // As they are, in so many bits
            const plain: u32 = @intCast(s.get(5));
            while (i < end) : (i += 1) out[i] = if (plain == 0) 0 else s.signed(plain);
        } else while (i < end) : (i += 1) {
            const v = (try s.zeros() << @as(u6, @intCast(k))) | s.get(k);
            out[i] = @as(i64, @intCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
        }
        if (s.over()) return error.Cut;
    }
}

const Bits = struct {
    b: []const u8,
    at: usize = 0,

    /// At least the next 57 bits, from the top; zeros behind the end.
    fn peek(s: *const Bits) u64 {
        const i = s.at / 8;
        const x: u64 = if (i + 8 <= s.b.len) std.mem.readInt(u64, s.b[i..][0..8], .big) else blk: {
            var y: u64 = 0;
            for (0..8) |k| y = (y << 8) | @as(u64, if (i + k < s.b.len) s.b[i + k] else 0);
            break :blk y;
        };
        return x << @as(u6, @intCast(s.at % 8));
    }
    fn get(s: *Bits, n: u32) u64 {
        if (n == 0) return 0;
        const x = s.peek() >> @as(u6, @intCast(64 - n));
        s.at += n;
        return x;
    }
    /// `n`: 1 to 33.
    fn signed(s: *Bits, n: u32) i64 {
        const x: i64 = @bitCast(s.peek());
        s.at += n;
        return x >> @as(u6, @intCast(64 - n));
    }
    /// How many zeros stand before the next one, which is taken too.
    fn zeros(s: *Bits) Error!u64 {
        var n: u64 = 0;
        while (true) {
            const x = s.peek();
            const z = @clz(x);
            if (z < 57) {
                s.at += z + 1;
                return n + z;
            }
            s.at += 57;
            n += 57;
            if (s.over()) return error.Cut;
        }
    }
    fn over(s: *const Bits) bool {
        return s.at > s.b.len * 8;
    }
};

fn sum8(b: []const u8) u8 {
    var c: u8 = 0;
    for (b) |x| c = table8[c ^ x];
    return c;
}
fn sum16(b: []const u8) u16 {
    var c: u16 = 0;
    for (b) |x| c = (c << 8) ^ table16[(c >> 8) ^ x];
    return c;
}
const table8 = blk: {
    @setEvalBranchQuota(10_000);
    var l: [256]u8 = undefined;
    for (&l, 0..) |*x, i| {
        var c: u8 = i;
        for (0..8) |_| c = (c << 1) ^ (if (c & 0x80 != 0) @as(u8, 0x07) else 0);
        x.* = c;
    }
    break :blk l;
};
const table16 = blk: {
    @setEvalBranchQuota(10_000);
    var l: [256]u16 = undefined;
    for (&l, 0..) |*x, i| {
        var c: u16 = @as(u16, i) << 8;
        for (0..8) |_| c = (c << 1) ^ (if (c & 0x8000 != 0) @as(u16, 0x8005) else 0);
        x.* = c;
    }
    break :blk l;
};

const t = std.testing;
const T = struct {
    var out: Samples = undefined;
    /// Where the first frame begins, and what the head says.
    fn open(b: []const u8) !struct { usize, Info } {
        try t.expectEqualStrings("fLaC", b[0..4]);
        var at: usize = 4;
        const info = Info.read(b[8..][0..Info.size]).?;
        while (true) {
            const last = b[at] & 0x80 != 0;
            at += 4 + @as(usize, std.mem.readInt(u24, b[at + 1 ..][0..3], .big));
            if (last) return .{ at, info };
        }
    }
};
test "the samples of a file are the ones that went in" {
    // By the sum over them that the encoder (ffmpeg) wrote into the head:
    // 16 bits in two channels with guesses from many samples before; and 24
    // bits in one, silent, then a tone, then noise.
    for ([_][]const u8{ @embedFile("testdata/tone.flac"), @embedFile("testdata/deep.flac") }, [_]u32{ 44100, 8000 }, [_]u32{ 2, 1 }, [_]u32{ 16, 24 }) |b, rate, channels, bits| {
        var at, const info = try T.open(b);
        try t.expect(info.rate == rate and info.channels == channels and info.bits == bits);
        var sum: std.crypto.hash.Md5 = .init(.{});
        var n: usize = 0;
        while (at < b.len) {
            try t.expect(begins(b[at..], &info));
            const f = try frame(b[at..], &info, &T.out);
            for (0..f.n) |i| for (0..channels) |c| {
                var four: [4]u8 = undefined;
                std.mem.writeInt(i32, &four, @intCast(T.out[c][i]), .little);
                sum.update(four[0 .. bits / 8]);
            };
            // Without its end it is no frame, and says why.
            if (f.size > 100) try t.expectError(error.Cut, frame(b[at..][0 .. f.size / 2], &info, &T.out));
            n += f.n;
            at += f.size;
        }
        try t.expectEqual(info.samples, n);
        var got: [16]u8 = undefined;
        sum.final(&got);
        try t.expectEqualSlices(u8, b[26..42], &got);
    }
}
test "whatever is in it, it ends" {
    const S = struct {
        var b: [@embedFile("testdata/tone.flac").len]u8 = undefined;
    };
    var r = std.Random.DefaultPrng.init(7);
    for (0..300) |k| {
        S.b = @embedFile("testdata/tone.flac").*;
        var at, const info = try T.open(&S.b);
        const from = at;
        for (0..k % 40 + 1) |_| S.b[from + r.random().uintLessThan(usize, S.b.len - from)] = r.random().int(u8);
        // (a sum hides most of the damage: here the codes are read all the same)
        var s: Bits = .{ .b = S.b[from + 8 + k % 5 ..], .at = k % 8 };
        channel(&s, 17, T.out[0][0..4096]) catch {};
        while (at < S.b.len) at += if (frame(S.b[at..], &info, &T.out)) |f| f.size else |_| 1;
    }
    try t.expect(Info.read(&@as([Info.size]u8, @splat(0))) == null);
}
