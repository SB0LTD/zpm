//! Reads the header of a WAVE file and turns its samples into numbers. The
//! caller reads the file; `parse` needs its beginning, up to the samples.
//! PCM of 8, 16, 24 and 32 bits and 32 bit floats, one to eight channels.
//! Layer 0: pure computation.
const std = @import("std");

pub const Error = error{
    /// Not a WAVE file.
    NotWave,
    /// A WAVE file, but of a kind this can not read.
    Unsupported,
    /// The samples begin after the bytes given: read more.
    MoreNeeded,
};

pub const Info = struct {
    rate: u32,
    channels: u16,
    bits: u16,
    float: bool,
    /// Where the samples are in the file, whole frames only.
    offset: u64,
    bytes: u64,

    pub fn frameBytes(i: *const Info) u32 {
        return @as(u32, i.channels) * (i.bits / 8);
    }
    pub fn frames(i: *const Info) u64 {
        return i.bytes / i.frameBytes();
    }
    pub fn ms(i: *const Info) u64 {
        return i.frames() * 1000 / i.rate;
    }
    /// Channel `c` of a frame's bytes, -1 to 1.
    pub fn sample(i: *const Info, frame: []const u8, c: usize) f32 {
        const n = i.bits / 8;
        const b = frame[c * n ..][0..n];
        return switch (i.bits) {
            8 => (@as(f32, @floatFromInt(b[0])) - 128) / 128,
            16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / 32768,
            24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b[0..3], .little))) / 8388608,
            else => if (i.float) blk: {
                const v: f32 = @bitCast(std.mem.readInt(u32, b[0..4], .little));
                break :blk if (std.math.isFinite(v)) std.math.clamp(v, -1, 1) else 0;
            } else @as(f32, @floatFromInt(std.mem.readInt(i32, b[0..4], .little))) / 2147483648,
        };
    }
    /// All channels of a frame as one.
    pub fn mono(i: *const Info, frame: []const u8) f32 {
        var sum: f32 = 0;
        for (0..i.channels) |c| sum += i.sample(frame, c);
        return sum / @as(f32, @floatFromInt(i.channels));
    }
};

pub fn parse(head: []const u8, file_size: u64) Error!Info {
    if (head.len < 12 or !std.mem.eql(u8, head[0..4], "RIFF") or !std.mem.eql(u8, head[8..12], "WAVE")) return error.NotWave;
    var info: ?Info = null;
    var at: u64 = 12;
    while (at + 8 <= file_size) {
        if (at + 8 > head.len) return error.MoreNeeded;
        const p: usize = @intCast(at);
        const size = std.mem.readInt(u32, head[p + 4 ..][0..4], .little);
        const body = at + 8;
        if (std.mem.eql(u8, head[p..][0..4], "fmt ")) {
            if (size < 16) return error.NotWave;
            if (body + size > head.len) return if (body + size > file_size) error.NotWave else error.MoreNeeded;
            const f = head[@intCast(body)..][0..size];
            var tag = std.mem.readInt(u16, f[0..2], .little);
            // "Extensible": the real kind begins the sub-format.
            if (tag == 0xfffe and size >= 40) tag = std.mem.readInt(u16, f[24..26], .little);
            const x: Info = .{
                .channels = std.mem.readInt(u16, f[2..4], .little),
                .rate = std.mem.readInt(u32, f[4..8], .little),
                .bits = std.mem.readInt(u16, f[14..16], .little),
                .float = tag == 3,
                .offset = 0,
                .bytes = 0,
            };
            if (tag != 1 and tag != 3) return error.Unsupported;
            const known = if (x.float) x.bits == 32 else x.bits == 8 or x.bits == 16 or x.bits == 24 or x.bits == 32;
            if (!known or x.channels == 0 or x.channels > 8 or x.rate < 1000 or x.rate > 768_000) return error.Unsupported;
            info = x;
        } else if (std.mem.eql(u8, head[p..][0..4], "data")) {
            var x = info orelse return error.NotWave;
            x.offset = body;
            // A recorder that was cut off leaves a size of 0 or too much.
            const there = file_size - body;
            x.bytes = if (size == 0 or size > there) there else size;
            x.bytes -= x.bytes % x.frameBytes();
            return x;
        }
        at = body + size + (size & 1);
    }
    return error.NotWave;
}

const t = std.testing;
fn make(out: []u8, tag: u16, bits: u16, extra: []const u8, data: []const u8) []u8 {
    var n: usize = 0;
    const W = struct {
        fn put(o: []u8, at: *usize, s: []const u8) void {
            @memcpy(o[at.*..][0..s.len], s);
            at.* += s.len;
        }
        fn int(o: []u8, at: *usize, comptime T: type, v: T) void {
            std.mem.writeInt(T, o[at.*..][0..@sizeOf(T)], v, .little);
            at.* += @sizeOf(T);
        }
    };
    W.put(out, &n, "RIFF");
    W.int(out, &n, u32, 0);
    W.put(out, &n, "WAVE");
    W.put(out, &n, extra);
    W.put(out, &n, "fmt ");
    W.int(out, &n, u32, 16);
    W.int(out, &n, u16, tag);
    W.int(out, &n, u16, 2);
    W.int(out, &n, u32, 8000);
    W.int(out, &n, u32, 0);
    W.int(out, &n, u16, 0);
    W.int(out, &n, u16, bits);
    W.put(out, &n, "data");
    W.int(out, &n, u32, @intCast(data.len));
    W.put(out, &n, data);
    return out[0..n];
}
test "wav_read: kinds, other chunks and broken files" {
    var buf: [256]u8 = undefined;
    const f = make(&buf, 1, 16, "LIST\x03\x00\x00\x00abc\x00", &.{ 0, 0x40, 0, 0xc0, 0, 0x80, 0xff, 0x7f, 9 });
    const i = try parse(f, f.len);
    try t.expect(i.frames() == 2 and i.rate == 8000 and i.channels == 2);
    const d = f[@intCast(i.offset)..];
    try t.expectEqual(0.5, i.sample(d, 0));
    try t.expectEqual(-0.5, i.sample(d, 1));
    try t.expectEqual(0, i.mono(d));
    try t.expectEqual(-1, i.sample(d[4..], 0));
    const g = make(&buf, 3, 32, "", &.{ 0, 0, 0, 0x3f, 0, 0, 0xc0, 0x7f });
    const j = try parse(g, g.len);
    try t.expect(j.sample(g[@intCast(j.offset)..], 0) == 0.5 and j.sample(g[@intCast(j.offset)..], 1) == 0);
    const k = make(&buf, 1, 24, "", &.{ 0, 0, 0x40, 0, 0, 0xc0 });
    try t.expectEqual(0.5, (try parse(k, k.len)).sample(k[44..], 0));
    try t.expectError(error.Unsupported, parse(make(&buf, 85, 16, "", ""), 44));
    try t.expectError(error.NotWave, parse("ID3 something else", 18));
    try t.expectError(error.MoreNeeded, parse(f[0..20], f.len));
    var prng = std.Random.DefaultPrng.init(3);
    for (0..2000) |_| {
        _ = make(&buf, 1, 16, "", "12345678");
        for (0..3) |_| buf[12 + prng.random().uintLessThan(usize, 40)] = prng.random().int(u8);
        const x = parse(buf[0..52], 52) catch continue;
        try t.expect(x.offset + x.bytes <= 52);
    }
}
