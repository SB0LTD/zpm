//! JPEG stills into packed RGB: baseline, extended, progressive and lossless
//! (ITU-T T.81), with Huffman or arithmetic codes, 8 or 12 bits a sample (2 to
//! 16 without loss); grey, YCbCr, RGB, CMYK and YCCK. Of more than 8 bits the
//! high ones are kept.
//!
//! The pixels are those of libjpeg-turbo's defaults, which is what a vision
//! model's reference reads its pictures with (Pillow), bit for bit: the
//! accurate integer IDCT (jidctint.c), triangle upsampling for halved
//! chroma (jdsample.c) and its fixed-point YCbCr conversion (jdcolor.c).
//! CMYK goes to RGB as Pillow does it, taking Adobe's inverted values.
//!
//! No heap: `workBytes` says how much memory a picture needs beside its
//! output. Bytes are untrusted: a file that ends early, contradicts itself
//! or holds codes that make no sense is an error, never a crash and never a
//! half grey picture. For camera streams see video/mjpeg.sig.
const std = @import("std");

pub const Error = error{
    NotJpeg,
    /// Pictures in layers of sizes (hierarchical), lossless ones with
    /// arithmetic codes or thinned colours, two or more than four components.
    Unsupported,
    Corrupt,
    Truncated,
    /// `work` or `out` is smaller than asked for.
    NoRoom,
};

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const Component = struct {
    id: u8 = 0,
    h: u32 = 0,
    v: u32 = 0,
    table: u8 = 0,
    /// Samples that belong to the picture.
    width: usize = 0,
    height: usize = 0,
    /// Blocks kept, whole MCUs.
    across: usize = 0,
    down: usize = 0,
    /// Blocks in a scan of this component alone.
    own_across: usize = 0,
    own_down: usize = 0,
    /// Where its coefficients and its samples begin.
    coefficients: usize = 0,
    samples: usize = 0,
    dc: i32 = 0,
    /// Of arithmetic codes, by the last difference.
    context: u8 = 0,
    /// A scan gave it its DC values.
    seen: bool = false,
    /// Bits that a lossless scan left out.
    left_out: u4 = 0,
};

pub const Info = struct {
    width: u32,
    height: u32,
    progressive: bool,
    arithmetic: bool = false,
    lossless: bool = false,
    /// Bits of a sample.
    precision: u8 = 8,
    components: u8,
    parts: [4]Component,
    max_h: u32,
    max_v: u32,
    blocks: usize,

    /// Bytes `decode` needs in `work`.
    pub fn workBytes(self: *const Info) usize {
        // Two for a coefficient and one for a sample.
        return self.blocks * 64 * 3;
    }
    pub fn outBytes(self: *const Info) usize {
        return @as(usize, self.width) * self.height * 3;
    }
};

fn be16(data: []const u8, at: usize) u32 {
    return (@as(u32, data[at]) << 8) | data[at + 1];
}

const Segment = struct { marker: u8, body: []const u8, end: usize };

/// The marker segment at or after `at`, whose fill bytes are passed over.
fn segment(data: []const u8, at: usize) Error!Segment {
    var i = at;
    if (i >= data.len) return error.Truncated;
    if (data[i] != 0xff) return error.Corrupt;
    while (i < data.len and data[i] == 0xff) i += 1;
    if (i == data.len) return error.Truncated;
    const marker = data[i];
    i += 1;
    if (marker == 0xd8 or marker == 0xd9 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) return .{ .marker = marker, .body = &.{}, .end = i };
    if (data.len - i < 2) return error.Truncated;
    const len = be16(data, i);
    if (len < 2) return error.Corrupt;
    if (len > data.len - i) return error.Truncated;
    return .{ .marker = marker, .body = data[i + 2 .. i + len], .end = i + len };
}

/// Size and layout, from the headers alone.
pub fn readInfo(data: []const u8) Error!Info {
    if (data.len < 4 or data[0] != 0xff or data[1] != 0xd8) return error.NotJpeg;
    var at: usize = 2;
    while (true) {
        const s = try segment(data, at);
        at = s.end;
        switch (s.marker) {
            0xc0...0xc3, 0xc9, 0xca => return frame(data, at, s.body, s.marker),
            0xc5...0xc7, 0xcb, 0xcd...0xcf => return error.Unsupported,
            0xd9, 0xda => return error.Corrupt,
            else => {},
        }
    }
}

/// The height of a frame that does not say it: it comes behind the first scan
/// (T.81 B.2.5).
fn lateHeight(data: []const u8, from: usize) Error!u32 {
    var at = from;
    while (true) {
        const s = try segment(data, at);
        at = s.end;
        if (s.marker == 0xda) break;
        if (s.marker == 0xd9) return error.Corrupt;
    }
    while (at + 1 < data.len) : (at += 1) if (data[at] == 0xff) switch (data[at + 1]) {
        0, 0xff, 0xd0...0xd7 => {},
        0xdc => {
            const s = try segment(data, at);
            if (s.body.len < 2) return error.Corrupt;
            const height = be16(s.body, 0);
            return if (height == 0) error.Corrupt else height;
        },
        else => return error.Corrupt,
    };
    return error.Truncated;
}

fn frame(data: []const u8, behind: usize, body: []const u8, marker: u8) Error!Info {
    if (body.len < 6) return error.Corrupt;
    var info: Info = .{
        .height = be16(body, 1),
        .width = be16(body, 3),
        .progressive = marker == 0xc2 or marker == 0xca,
        .arithmetic = marker >= 0xc9,
        .lossless = marker == 0xc3,
        .precision = body[0],
        .components = body[5],
        .parts = @splat(.{}),
        .max_h = 1,
        .max_v = 1,
        .blocks = 0,
    };
    const known = if (info.lossless) info.precision >= 2 and info.precision <= 16 else info.precision == 8 or (info.precision == 12 and marker != 0xc0);
    if (!known) return error.Unsupported;
    if (info.width == 0) return error.Corrupt;
    if (info.height == 0) info.height = try lateHeight(data, behind);
    const n = info.components;
    if (n != 1 and n != 3 and n != 4) return error.Unsupported;
    if (body.len < 6 + @as(usize, n) * 3) return error.Corrupt;
    var in_mcu: u32 = 0;
    for (info.parts[0..n], 0..) |*c, i| {
        const b = body[6 + i * 3 ..][0..3];
        c.* = .{ .id = b[0], .h = b[1] >> 4, .v = b[1] & 15, .table = b[2] };
        for (info.parts[0..i]) |other| if (other.id == c.id) return error.Corrupt;
        if (c.h == 0 or c.h > 4 or c.v == 0 or c.v > 4 or c.table > 3) return error.Corrupt;
        if (info.lossless) {
            // Alone it has nothing to be thinner than.
            if (n > 1 and c.h * c.v != 1) return error.Unsupported;
            c.h = 1;
            c.v = 1;
        }
        in_mcu += c.h * c.v;
        info.max_h = @max(info.max_h, c.h);
        info.max_v = @max(info.max_v, c.v);
    }
    if (n > 1 and in_mcu > 10) return error.Corrupt;
    const mcus_across = ceil(info.width, 8 * info.max_h);
    const mcus_down = ceil(info.height, 8 * info.max_v);
    for (info.parts[0..n]) |*c| {
        c.width = ceil(info.width * c.h, info.max_h);
        c.height = ceil(info.height * c.v, info.max_v);
        c.own_across = ceil(c.width, 8);
        c.own_down = ceil(c.height, 8);
        c.across = mcus_across * c.h;
        c.down = mcus_down * c.v;
        c.coefficients = info.blocks * 64;
        c.samples = info.blocks * 64;
        info.blocks += c.across * c.down;
    }
    return info;
}

fn ceil(a: usize, b: usize) usize {
    return (a + b - 1) / b;
}

// ── Huffman codes ───────────────────────────────────────────────────────────

const look = 9;
const Huffman = struct {
    /// (length << 8) | symbol by the next bits; 0: a longer code.
    fast: [1 << look]u16,
    limit: [17]u32,
    delta: [17]i32,
    symbols: [256]u8,
    set: bool = false,

    fn build(self: *Huffman, counts: *const [16]u8, symbols: []const u8) Error!void {
        self.fast = @splat(0);
        @memcpy(self.symbols[0..symbols.len], symbols);
        var code: u32 = 0;
        var k: usize = 0;
        for (1..17) |len| {
            const count = counts[len - 1];
            self.delta[len] = @as(i32, @intCast(k)) - @as(i32, @intCast(code));
            for (0..count) |_| {
                if (code >= @as(u32, 1) << @intCast(len)) return error.Corrupt;
                if (len <= look) {
                    const shift: u5 = @intCast(look - len);
                    @memset(self.fast[code << shift ..][0 .. @as(usize, 1) << shift], @intCast((len << 8) | symbols[k]));
                }
                code += 1;
                k += 1;
            }
            self.limit[len] = code << @intCast(16 - len);
            code <<= 1;
        }
        self.set = true;
    }
};

const Bits = struct {
    data: []const u8,
    at: usize,
    hold: u64 = 0,
    count: u32 = 0,
    /// Zero bits given after the scan's own ran out.
    spare: u32 = 0,

    fn fill(self: *Bits) void {
        while (self.count <= 56) {
            var byte: u8 = 0;
            const here = self.at < self.data.len and (self.data[self.at] != 0xff or (self.at + 1 < self.data.len and self.data[self.at + 1] == 0));
            if (here) {
                byte = self.data[self.at];
                self.at += if (byte == 0xff) 2 else 1;
            } else self.spare += 8;
            self.hold |= @as(u64, byte) << @intCast(56 - self.count);
            self.count += 8;
        }
    }
    /// Bits were used that the file does not have.
    fn overrun(self: *const Bits) bool {
        return self.spare > self.count;
    }
    fn take(self: *Bits, n: u32) u32 {
        if (n == 0) return 0;
        if (self.count < n) self.fill();
        const out: u32 = @intCast(self.hold >> @intCast(64 - n));
        self.hold <<= @intCast(n);
        self.count -= n;
        return out;
    }
    /// A number of `n` bits as T.81 F.12 extends it.
    fn number(self: *Bits, n: u32) i32 {
        if (n == 0) return 0;
        const raw: i32 = @intCast(self.take(n));
        return if (raw < @as(i32, 1) << @intCast(n - 1)) raw - (@as(i32, 1) << @intCast(n)) + 1 else raw;
    }
    fn symbol(self: *Bits, table: *const Huffman) Error!u8 {
        if (self.count < 16) self.fill();
        const short = table.fast[@intCast(self.hold >> (64 - look))];
        if (short != 0) {
            const len = short >> 8;
            self.hold <<= @intCast(len);
            self.count -= len;
            return @truncate(short);
        }
        const next: u32 = @intCast(self.hold >> 48);
        for (look + 1..17) |len| if (next < table.limit[len]) {
            const index = @as(i32, @intCast(next >> @intCast(16 - len))) + table.delta[len];
            if (index < 0 or index > 255) return error.Corrupt;
            self.hold <<= @intCast(len);
            self.count -= @intCast(len);
            return table.symbols[@intCast(index)];
        };
        return error.Corrupt;
    }
};

// ── Arithmetic codes ────────────────────────────────────────────────────────

/// T.81 table D.3, from libjpeg-turbo's jaricom.c: how likely the rarer
/// answer is; the next state after it, with 128 when the answers change
/// places; the next state after the usual one. The last state stays at a half.
const chances = [114]struct { u16, u8, u8 }{
    .{ 0x5a1d, 129, 1 }, .{ 0x2586, 14, 2 }, .{ 0x1114, 16, 3 }, .{ 0x080b, 18, 4 }, .{ 0x03d8, 20, 5 }, .{ 0x01da, 23, 6 }, .{ 0x00e5, 25, 7 },
    .{ 0x006f, 28, 8 }, .{ 0x0036, 30, 9 }, .{ 0x001a, 33, 10 }, .{ 0x000d, 35, 11 }, .{ 0x0006, 9, 12 }, .{ 0x0003, 10, 13 }, .{ 0x0001, 12, 13 },
    .{ 0x5a7f, 143, 15 }, .{ 0x3f25, 36, 16 }, .{ 0x2cf2, 38, 17 }, .{ 0x207c, 39, 18 }, .{ 0x17b9, 40, 19 }, .{ 0x1182, 42, 20 },
    .{ 0x0cef, 43, 21 }, .{ 0x09a1, 45, 22 }, .{ 0x072f, 46, 23 }, .{ 0x055c, 48, 24 }, .{ 0x0406, 49, 25 }, .{ 0x0303, 51, 26 }, .{ 0x0240, 52, 27 },
    .{ 0x01b1, 54, 28 }, .{ 0x0144, 56, 29 }, .{ 0x00f5, 57, 30 }, .{ 0x00b7, 59, 31 }, .{ 0x008a, 60, 32 }, .{ 0x0068, 62, 33 }, .{ 0x004e, 63, 34 },
    .{ 0x003b, 32, 35 }, .{ 0x002c, 33, 9 }, .{ 0x5ae1, 165, 37 }, .{ 0x484c, 64, 38 }, .{ 0x3a0d, 65, 39 }, .{ 0x2ef1, 67, 40 }, .{ 0x261f, 68, 41 },
    .{ 0x1f33, 69, 42 }, .{ 0x19a8, 70, 43 }, .{ 0x1518, 72, 44 }, .{ 0x1177, 73, 45 }, .{ 0x0e74, 74, 46 }, .{ 0x0bfb, 75, 47 }, .{ 0x09f8, 77, 48 },
    .{ 0x0861, 78, 49 }, .{ 0x0706, 79, 50 }, .{ 0x05cd, 48, 51 }, .{ 0x04de, 50, 52 }, .{ 0x040f, 50, 53 }, .{ 0x0363, 51, 54 }, .{ 0x02d4, 52, 55 },
    .{ 0x025c, 53, 56 }, .{ 0x01f8, 54, 57 }, .{ 0x01a4, 55, 58 }, .{ 0x0160, 56, 59 }, .{ 0x0125, 57, 60 }, .{ 0x00f6, 58, 61 }, .{ 0x00cb, 59, 62 },
    .{ 0x00ab, 61, 63 }, .{ 0x008f, 61, 32 }, .{ 0x5b12, 193, 65 }, .{ 0x4d04, 80, 66 }, .{ 0x412c, 81, 67 }, .{ 0x37d8, 82, 68 },
    .{ 0x2fe8, 83, 69 }, .{ 0x293c, 84, 70 }, .{ 0x2379, 86, 71 }, .{ 0x1edf, 87, 72 }, .{ 0x1aa9, 87, 73 }, .{ 0x174e, 72, 74 }, .{ 0x1424, 72, 75 },
    .{ 0x119c, 74, 76 }, .{ 0x0f6b, 74, 77 }, .{ 0x0d51, 75, 78 }, .{ 0x0bb6, 77, 79 }, .{ 0x0a40, 77, 48 }, .{ 0x5832, 208, 81 },
    .{ 0x4d1c, 88, 82 }, .{ 0x438e, 89, 83 }, .{ 0x3bdd, 90, 84 }, .{ 0x34ee, 91, 85 }, .{ 0x2eae, 92, 86 }, .{ 0x299a, 93, 87 }, .{ 0x2516, 86, 71 },
    .{ 0x5570, 216, 89 }, .{ 0x4ca9, 95, 90 }, .{ 0x44d9, 96, 91 }, .{ 0x3e22, 97, 92 }, .{ 0x3824, 99, 93 }, .{ 0x32b4, 99, 94 },
    .{ 0x2e17, 93, 86 }, .{ 0x56a8, 223, 96 }, .{ 0x4f46, 101, 97 }, .{ 0x47e5, 102, 98 }, .{ 0x41cf, 103, 99 }, .{ 0x3c3d, 104, 100 },
    .{ 0x375e, 99, 93 }, .{ 0x5231, 105, 102 }, .{ 0x4c0f, 106, 103 }, .{ 0x4639, 107, 104 }, .{ 0x415e, 103, 99 }, .{ 0x5627, 233, 106 },
    .{ 0x50e7, 108, 107 }, .{ 0x4b85, 109, 103 }, .{ 0x5597, 110, 109 }, .{ 0x504f, 111, 107 }, .{ 0x5a10, 238, 111 }, .{ 0x5522, 112, 109 },
    .{ 0x59eb, 240, 111 }, .{ 0x5a1d, 113, 113 },
};

/// T.81 annex D and F.2.4, in the layout of libjpeg-turbo's jdarith.c.
const Arithmetic = struct {
    data: []const u8,
    at: usize,
    c: u32 = 0,
    a: u32 = 0,
    shift: i32 = -16,
    /// Bytes asked for behind the end of the file. (Behind a scan that ends
    /// with a marker any number of zeros is right: they are not written.)
    spare: u32 = 0,
    /// A state for each question, and 128 when the usual answer is 1.
    dc: [4][64]u8 = @splat(@splat(0)),
    ac: [4][256]u8 = @splat(@splat(0)),
    /// What a DAC segment says of the tables.
    small: [4]u4 = @splat(0),
    large: [4]u4 = @splat(1),
    turn: [4]u8 = @splat(5),

    /// At the start of a scan and after each restart.
    fn begin(e: *Arithmetic, at: usize) void {
        e.* = .{ .data = e.data, .at = at, .small = e.small, .large = e.large, .turn = e.turn };
    }
    fn byte(e: *Arithmetic) u8 {
        var i = e.at;
        if (i < e.data.len and e.data[i] != 0xff) {
            e.at = i + 1;
            return e.data[i];
        }
        while (i < e.data.len and e.data[i] == 0xff) i += 1;
        if (i == e.data.len) {
            e.at = i;
            e.spare +|= 1;
            return 0;
        }
        // (a marker stays where it is)
        if (e.data[i] != 0) return 0;
        e.at = i + 1;
        return 0xff;
    }
    fn bit(e: *Arithmetic, state: *u8) u1 {
        while (e.a < 0x8000) {
            e.shift -= 1;
            if (e.shift < 0) {
                e.c = (e.c << 8) | e.byte();
                e.shift += 8;
                if (e.shift < 0) {
                    e.shift += 1;
                    if (e.shift == 0) e.a = 0x8000;
                }
            }
            e.a <<= 1;
        }
        const before = state.*;
        const rare: u32, const after_rare, const after_usual = chances[before & 0x7f];
        const usual: u1 = @intCast(before >> 7);
        e.a -= rare;
        const line = e.a << @intCast(e.shift);
        if (e.c >= line) {
            e.c -= line;
            const swapped = e.a < rare;
            e.a = rare;
            state.* = (before & 0x80) ^ (if (swapped) after_usual else after_rare);
            return if (swapped) usual else ~usual;
        }
        if (e.a >= 0x8000) return usual;
        const swapped = e.a < rare;
        state.* = (before & 0x80) ^ (if (swapped) after_rare else after_usual);
        return if (swapped) ~usual else usual;
    }
    /// A sign, or a bit of refinement: both answers are as likely.
    fn even(e: *Arithmetic) u1 {
        var half: u8 = 113;
        return e.bit(&half);
    }
    /// The lower bits of a number whose highest is `top`, then one more.
    fn rest(e: *Arithmetic, state: *u8, top: u32) i32 {
        var v = top;
        var one = top >> 1;
        while (one != 0) : (one >>= 1) if (e.bit(state) != 0) {
            v |= one;
        };
        return @intCast(v + 1);
    }
    fn difference(e: *Arithmetic, table: u8, context: *u8) Error!i32 {
        const states = &e.dc[table];
        const s: usize = context.*;
        if (e.bit(&states[s]) == 0) {
            context.* = 0;
            return 0;
        }
        const minus = e.bit(&states[s + 1]);
        var k = s + 2 + minus;
        var top: u32 = e.bit(&states[k]);
        if (top != 0) {
            k = 20;
            while (e.bit(&states[k]) != 0) {
                top <<= 1;
                if (top == 0x8000) return error.Corrupt;
                k += 1;
            }
        }
        context.* = if (top < (@as(u32, 1) << e.small[table]) >> 1) 0 else (if (top > (@as(u32, 1) << e.large[table]) >> 1) @as(u8, 12) else 4) + @as(u8, minus) * 4;
        const v = e.rest(&states[k + 14], top);
        return if (minus != 0) -v else v;
    }
    /// The first pass over coefficients `first` to `last`.
    fn coefficients(e: *Arithmetic, table: u8, first: usize, last: usize, low: u5, block: *[64]i16) Error!void {
        const states = &e.ac[table];
        var k = first;
        while (k <= last) : (k += 1) {
            var s = 3 * (k - 1);
            // The end of the block.
            if (e.bit(&states[s]) != 0) return;
            while (e.bit(&states[s + 1]) == 0) {
                s += 3;
                k += 1;
                if (k > last) return error.Corrupt;
            }
            const minus = e.even();
            s += 2;
            var top: u32 = e.bit(&states[s]);
            if (top != 0 and e.bit(&states[s]) != 0) {
                top = 2;
                s = if (k <= e.turn[table]) 189 else 217;
                while (e.bit(&states[s]) != 0) {
                    top <<= 1;
                    if (top == 0x8000) return error.Corrupt;
                    s += 1;
                }
            }
            const v = e.rest(&states[s + 14], top);
            block[zigzag[k]] = @truncate((if (minus != 0) -v else v) << low);
        }
    }
    /// One bit more for each of them.
    fn refine(e: *Arithmetic, table: u8, first: usize, last: usize, low: u5, block: *[64]i16) Error!void {
        const states = &e.ac[table];
        const one = @as(i16, 1) << @intCast(low);
        // Where the block ended until now.
        var end = last;
        while (end > 0 and block[zigzag[end]] == 0) end -= 1;
        var k = first;
        while (k <= last) : (k += 1) {
            var s = 3 * (k - 1);
            if (k > end and e.bit(&states[s]) != 0) return;
            while (true) {
                const at = &block[zigzag[k]];
                if (at.* != 0) {
                    if (e.bit(&states[s + 2]) != 0) at.* = if (at.* < 0) at.* -| one else at.* +| one;
                    break;
                }
                if (e.bit(&states[s + 1]) != 0) {
                    at.* = if (e.even() != 0) -one else one;
                    break;
                }
                s += 3;
                k += 1;
                if (k > last) return error.Corrupt;
            }
        }
    }
    /// To the restart marker, which has to be the one with this number.
    fn resync(e: *Arithmetic, expected: u8) Error!void {
        var at = e.at;
        while (at + 1 < e.data.len and (e.data[at] != 0xff or e.data[at + 1] == 0 or e.data[at + 1] == 0xff)) at += 1;
        if (at + 1 >= e.data.len) return error.Truncated;
        if (e.data[at + 1] != 0xd0 + expected) return error.Corrupt;
        e.begin(at + 2);
    }
};

// ── Decoding ────────────────────────────────────────────────────────────────

const Scan = struct {
    first: u8,
    last: u8,
    high: u8,
    low: u5,
    run: u32 = 0,
    bits: Bits,
    dc: [4]Huffman = undefined,
    ac: [4]Huffman = undefined,
    /// The longest differences and coefficients, in bits.
    most_dc: u8,
    most_ac: u8,
    arithmetic: Arithmetic,
};

const Color = enum { grey, ycc, rgb, cmyk, ycck };

/// Decode into `out`, RGB, rows from the top. `info` is from `readInfo`.
pub fn decode(data: []const u8, info: *const Info, work: []align(2) u8, out: []u8) Error!void {
    if (work.len < info.workBytes() or out.len < info.outBytes()) return error.NoRoom;
    var frame_info = info.*;
    const parts = frame_info.parts[0..info.components];
    const coefficients = std.mem.bytesAsSlice(i16, work[0 .. info.blocks * 128]);
    const samples = work[info.blocks * 128 ..][0 .. info.blocks * 64];
    @memset(coefficients, 0);

    var quant: [4][64]u16 = undefined;
    var quant_set: [4]bool = @splat(false);
    // The tables a component had at its first scan are its own.
    var own_quant: [4][64]u16 = undefined;
    const deep = info.precision == 12;
    var scan: Scan = .{ .first = 0, .last = 63, .high = 0, .low = 0, .bits = undefined, .most_dc = if (deep) 15 else 11, .most_ac = if (deep) 14 else 10, .arithmetic = .{ .data = data, .at = 0 } };
    for (&scan.dc, &scan.ac) |*d, *a| {
        d.set = false;
        a.set = false;
    }
    var restart: u32 = 0;
    var jfif = false;
    var adobe: ?u8 = null;
    var scans: u32 = 0;
    var at: usize = 2;
    while (true) {
        // A file may lack its last marker, if the picture is whole.
        const s = segment(data, at) catch |err| {
            if (scans != 0 and whole(parts) and at >= data.len) break;
            return err;
        };
        at = s.end;
        const body = s.body;
        switch (s.marker) {
            0xd9 => break,
            0xdb => {
                var i: usize = 0;
                while (i < body.len) {
                    const wide = body[i] >> 4;
                    const id = body[i] & 15;
                    if (wide > 1 or id > 3) return error.Corrupt;
                    const bytes = @as(usize, 64) << @intCast(wide);
                    if (body.len - i - 1 < bytes) return error.Corrupt;
                    for (0..64) |k| quant[id][zigzag[k]] = if (wide == 1) @intCast(be16(body, i + 1 + k * 2)) else body[i + 1 + k];
                    quant_set[id] = true;
                    i += 1 + bytes;
                }
            },
            0xc4 => {
                var i: usize = 0;
                while (i < body.len) {
                    if (body.len - i < 17) return error.Corrupt;
                    const class = body[i] >> 4;
                    const id = body[i] & 15;
                    if (class > 1 or id > 3) return error.Corrupt;
                    var total: usize = 0;
                    for (body[i + 1 ..][0..16]) |c| total += c;
                    if (total > 256 or body.len - i - 17 < total) return error.Corrupt;
                    try (if (class == 0) &scan.dc[id] else &scan.ac[id]).build(body[i + 1 ..][0..16], body[i + 17 ..][0..total]);
                    i += 17 + total;
                }
            },
            0xcc => {
                var i: usize = 0;
                while (i + 1 < body.len) : (i += 2) {
                    const id = body[i] & 15;
                    const v = body[i + 1];
                    if (body[i] > 0x1f or id > 3) return error.Corrupt;
                    if (body[i] >= 0x10) {
                        if (v == 0 or v > 63) return error.Corrupt;
                        scan.arithmetic.turn[id] = v;
                    } else {
                        if (v & 15 > v >> 4) return error.Corrupt;
                        scan.arithmetic.small[id] = @intCast(v & 15);
                        scan.arithmetic.large[id] = @intCast(v >> 4);
                    }
                }
            },
            0xdd => {
                if (body.len < 2) return error.Corrupt;
                restart = be16(body, 0);
            },
            0xe0 => {
                if (std.mem.startsWith(u8, body, "JFIF\x00")) jfif = true;
            },
            0xee => {
                if (body.len >= 12 and std.mem.startsWith(u8, body, "Adobe")) adobe = body[11];
            },
            0xda => {
                // Damaged files can hold thousands of scans of a huge picture.
                scans += 1;
                if (scans > 256) return error.Corrupt;
                if (body.len < 1) return error.Corrupt;
                const n = body[0];
                if (n == 0 or n > 4 or body.len < 4 + @as(usize, n) * 2) return error.Corrupt;
                var chosen: [4]*Component = undefined;
                var tables: [4][2]u8 = undefined;
                for (0..n) |i| {
                    const id = body[1 + i * 2];
                    const which = body[2 + i * 2];
                    chosen[i] = for (parts) |*c| {
                        if (c.id == id) break c;
                    } else return error.Corrupt;
                    for (chosen[0..i]) |other| if (other == chosen[i]) return error.Corrupt;
                    tables[i] = .{ which >> 4, which & 15 };
                    if (tables[i][0] > 3 or tables[i][1] > 3) return error.Corrupt;
                }
                const tail = body[1 + @as(usize, n) * 2 ..];
                scan.first = tail[0];
                scan.last = tail[1];
                scan.high = tail[2] >> 4;
                const low = tail[2] & 15;
                if (info.lossless) {
                    // `first` is how a sample is told from those before it.
                    if (scan.first < 1 or scan.first > 7 or low >= info.precision) return error.Corrupt;
                    scan.low = @intCast(low);
                    for (chosen[0..n], tables[0..n]) |c, table| {
                        if (!scan.dc[table[0]].set) return error.Corrupt;
                        c.left_out = @intCast(low);
                        c.seen = true;
                    }
                    scan.bits = .{ .data = data, .at = at };
                    try readPlain(&scan, info, chosen[0..n], tables[0..n], restart, coefficients);
                    at = scan.bits.at;
                    while (at < data.len and !(data[at] == 0xff and at + 1 < data.len and data[at + 1] != 0 and data[at + 1] != 0xff)) at += 1;
                    continue;
                }
                if (info.progressive) {
                    if (scan.last > 63 or scan.first > scan.last or low > 13 or scan.high > 13) return error.Corrupt;
                    if (scan.first == 0 and scan.last != 0) return error.Corrupt;
                    if (scan.first != 0 and n != 1) return error.Corrupt;
                    if (scan.high != 0 and scan.high != low + 1) return error.Corrupt;
                    scan.low = @intCast(low);
                } else {
                    scan.first = 0;
                    scan.last = 63;
                    scan.high = 0;
                    scan.low = 0;
                }
                for (chosen[0..n], tables[0..n]) |c, table| {
                    const needs_dc = scan.first == 0 and scan.high == 0;
                    if (!info.arithmetic) {
                        if (needs_dc and !scan.dc[table[0]].set) return error.Corrupt;
                        if (scan.last != 0 and !scan.ac[table[1]].set) return error.Corrupt;
                    }
                    if (!c.seen) {
                        if (scan.first != 0 or !quant_set[c.table]) return error.Corrupt;
                        own_quant[(@intFromPtr(c) - @intFromPtr(parts.ptr)) / @sizeOf(Component)] = quant[c.table];
                        c.seen = true;
                    }
                }
                scan.bits = .{ .data = data, .at = at };
                scan.arithmetic.begin(at);
                try readScan(&scan, info, chosen[0..n], tables[0..n], restart, coefficients);
                at = if (info.arithmetic) scan.arithmetic.at else scan.bits.at;
                // Bytes between the scan and the next marker are nobody's.
                while (at < data.len and !(data[at] == 0xff and at + 1 < data.len and data[at + 1] != 0 and data[at + 1] != 0xff)) at += 1;
            },
            else => {},
        }
    }
    if (!whole(parts)) return error.Truncated;
    for (parts, own_quant[0..parts.len]) |*c, *q| if (info.lossless) lift(info, c, coefficients, samples) else if (deep) render(c, q, coefficients, samples, 4) else render(c, q, coefficients, samples, 0);
    const color: Color = switch (info.components) {
        1 => .grey,
        3 => if (jfif) .ycc else if (adobe) |transform| (if (transform == 0) .rgb else .ycc) else if (parts[0].id == 'R' and parts[1].id == 'G' and parts[2].id == 'B') .rgb else if (info.lossless) .rgb else .ycc,
        else => if (adobe != null and adobe.? == 2) .ycck else .cmyk,
    };
    try writeRows(info, parts, samples, color, out);
}

fn whole(parts: []const Component) bool {
    for (parts) |c| if (!c.seen) return false;
    return true;
}

fn readScan(scan: *Scan, info: *const Info, chosen: []const *Component, tables: []const [2]u8, restart: u32, coefficients: []i16) Error!void {
    for (chosen) |c| {
        c.dc = 0;
        c.context = 0;
    }
    scan.run = 0;
    const alone = chosen.len == 1;
    const across = if (alone) chosen[0].own_across else ceil(info.width, 8 * info.max_h);
    const down = if (alone) chosen[0].own_down else ceil(info.height, 8 * info.max_v);
    var left = restart;
    var next_restart: u8 = 0;
    for (0..down) |y| for (0..across) |x| {
        if (restart != 0 and left == 0) {
            try (if (info.arithmetic) scan.arithmetic.resync(next_restart) else resync(&scan.bits, next_restart));
            next_restart = (next_restart + 1) & 7;
            for (chosen) |c| {
                c.dc = 0;
                c.context = 0;
            }
            scan.run = 0;
            left = restart;
        }
        left -%= 1;
        for (chosen, tables) |c, table| {
            const h = if (alone) 1 else c.h;
            const v = if (alone) 1 else c.v;
            for (0..v) |by| for (0..h) |bx| {
                const block = coefficients[c.coefficients + ((y * v + by) * c.across + x * h + bx) * 64 ..][0..64];
                try (if (info.arithmetic) codedBlock(scan, info.progressive, c, table, block) else readBlock(scan, info.progressive, c, &scan.dc[table[0]], &scan.ac[table[1]], block));
            };
        }
        if (if (info.arithmetic) scan.arithmetic.spare > 8 else scan.bits.overrun()) return error.Truncated;
    };
}
/// The same as `readBlock` with arithmetic codes.
fn codedBlock(scan: *Scan, progressive: bool, c: *Component, tables: [2]u8, block: *[64]i16) Error!void {
    const e = &scan.arithmetic;
    if (scan.first == 0) {
        if (scan.high == 0) {
            c.dc = @as(i16, @truncate(c.dc + try e.difference(tables[0], &c.context)));
            block[0] = @truncate(c.dc << scan.low);
        } else if (e.even() != 0) block[0] |= @as(i16, 1) << @intCast(scan.low);
        if (progressive) return;
    }
    const first = @max(1, scan.first);
    try (if (scan.high != 0) e.refine(tables[1], first, scan.last, scan.low, block) else e.coefficients(tables[1], first, scan.last, scan.low, block));
}

/// A scan without loss (T.81 annex H): each sample is told from its
/// neighbours. They are kept where others keep their coefficients.
fn readPlain(scan: *Scan, info: *const Info, chosen: []const *Component, tables: []const [2]u8, restart: u32, kept: []i16) Error!void {
    const width: usize = info.width;
    if (restart % width != 0) return error.Corrupt;
    var next_restart: u8 = 0;
    // The first line of a part has none above it.
    var fresh = true;
    for (0..info.height) |y| {
        if (restart != 0 and y != 0 and y % (restart / width) == 0) {
            try resync(&scan.bits, next_restart);
            next_restart = (next_restart + 1) & 7;
            fresh = true;
        }
        for (0..width) |x| {
            for (chosen, tables) |c, table| {
                const stride = c.across * 8;
                const plane: []u16 = @ptrCast(kept[c.samples..][0 .. stride * c.down * 8]);
                const size = try scan.bits.symbol(&scan.dc[table[0]]);
                if (size > 16) return error.Corrupt;
                const difference: i32 = if (size == 16) 32768 else scan.bits.number(size);
                const at = y * stride + x;
                const left: i32 = if (x > 0) plane[at - 1] else 0;
                const up: i32 = if (fresh) 0 else plane[at - stride];
                const corner: i32 = if (fresh or x == 0) 0 else plane[at - stride - 1];
                const told: i32 = if (fresh) (if (x == 0) @as(i32, 1) << @intCast(info.precision - scan.low - 1) else left) else if (x == 0) up else switch (scan.first) {
                    1 => left,
                    2 => up,
                    3 => corner,
                    4 => left + up - corner,
                    5 => left + ((up - corner) >> 1),
                    6 => up + ((left - corner) >> 1),
                    else => (left + up) >> 1,
                };
                plane[at] = @truncate(@as(u32, @bitCast(told + difference)));
            }
            if (scan.bits.overrun()) return error.Truncated;
        }
        fresh = false;
    }
}
/// Samples of any depth as 0 to 255.
fn lift(info: *const Info, c: *const Component, kept: []const i16, samples: []u8) void {
    const most = (@as(u32, 1) << @intCast(info.precision)) - 1;
    const many = c.across * c.down * 64;
    for (kept[c.samples..][0..many], samples[c.samples..][0..many]) |v, *o| {
        const full = @min(@as(u32, @as(u16, @bitCast(v))) << c.left_out, most);
        o.* = @intCast(if (info.precision >= 8) full >> @intCast(info.precision - 8) else (full * 255 + most / 2) / most);
    }
}

fn resync(bits: *Bits, expected: u8) Error!void {
    if (bits.overrun()) return error.Truncated;
    // The marker follows the padding of the last byte: whole bytes still in
    // hold mean the file has more than its MCUs.
    if (bits.count - bits.spare >= 8) return error.Corrupt;
    var at = bits.at;
    while (at + 1 < bits.data.len and bits.data[at] == 0xff and bits.data[at + 1] == 0xff) at += 1;
    if (at + 1 >= bits.data.len) return error.Truncated;
    if (bits.data[at] != 0xff or bits.data[at + 1] != 0xd0 + expected) return error.Corrupt;
    bits.* = .{ .data = bits.data, .at = at + 2 };
}

fn readBlock(scan: *Scan, progressive: bool, c: *Component, dc: *const Huffman, ac: *const Huffman, block: *[64]i16) Error!void {
    const bits = &scan.bits;
    if (scan.first == 0) {
        if (scan.high == 0) {
            const size = try bits.symbol(dc);
            if (size > scan.most_dc) return error.Corrupt;
            c.dc += bits.number(size);
            if (c.dc < -32768 or c.dc > 32767) return error.Corrupt;
            block[0] = @truncate(c.dc << scan.low);
        } else if (bits.take(1) != 0) block[0] |= @as(i16, 1) << @intCast(scan.low);
        if (progressive) return;
    }
    if (scan.high != 0) return refine(scan, ac, block);
    if (scan.run != 0) {
        scan.run -= 1;
        return;
    }
    var k: usize = @max(1, scan.first);
    while (k <= scan.last) {
        const symbol = try bits.symbol(ac);
        const zeros = symbol >> 4;
        const size = symbol & 15;
        if (size == 0) {
            if (zeros == 15) {
                k += 16;
                continue;
            }
            // Only a progressive scan has runs of blocks. In the others
            // libjpeg takes any such code as the end of the block.
            if (zeros != 0 and progressive) {
                scan.run = (@as(u32, 1) << @intCast(zeros)) - 1 + bits.take(zeros);
            }
            return;
        }
        k += zeros;
        if (k > scan.last or size > scan.most_ac) return error.Corrupt;
        block[zigzag[k]] = @truncate(bits.number(size) << scan.low);
        k += 1;
    }
}

/// One bit more for the coefficients of an AC scan (T.81 G.1.2.3).
fn refine(scan: *Scan, ac: *const Huffman, block: *[64]i16) Error!void {
    const bits = &scan.bits;
    const one = @as(i16, 1) << @intCast(scan.low);
    var k: usize = scan.first;
    if (scan.run == 0) {
        while (k <= scan.last) {
            const symbol = try bits.symbol(ac);
            var zeros: u32 = symbol >> 4;
            const size = symbol & 15;
            var value: i16 = 0;
            if (size == 0) {
                if (zeros != 15) {
                    scan.run = (@as(u32, 1) << @intCast(zeros)) + bits.take(zeros);
                    break;
                }
            } else {
                if (size != 1) return error.Corrupt;
                value = if (bits.take(1) != 0) one else -one;
            }
            while (k <= scan.last) : (k += 1) {
                const at = &block[zigzag[k]];
                if (at.* != 0) {
                    correct(bits, at, one);
                } else {
                    if (zeros == 0) {
                        if (value != 0) at.* = value;
                        k += 1;
                        break;
                    }
                    zeros -= 1;
                }
            }
        }
        if (scan.run == 0) return;
    }
    while (k <= scan.last) : (k += 1) {
        const at = &block[zigzag[k]];
        if (at.* != 0) correct(bits, at, one);
    }
    scan.run -= 1;
}

fn correct(bits: *Bits, at: *i16, one: i16) void {
    if (bits.take(1) == 0 or at.* & one != 0) return;
    at.* = if (at.* > 0) at.* +| one else at.* -| one;
}

// ── Samples ─────────────────────────────────────────────────────────────────

/// `more`: bits of a sample beyond eight.
fn render(c: *const Component, quant: *const [64]u16, coefficients: []const i16, samples: []u8, comptime more: u5) void {
    const stride = c.across * 8;
    const plane = samples[c.samples..][0 .. stride * c.down * 8];
    for (0..c.own_down) |y| for (0..c.own_across) |x| {
        inverse(coefficients[c.coefficients + (y * c.across + x) * 64 ..][0..64], quant, plane[y * 8 * stride + x * 8 ..], stride, more);
    };
}

/// jidctint.c, jpeg_idct_islow: 13 bits of constants, 2 more in pass one; of
/// deep samples only 1, or the numbers would grow too large.
fn inverse(block: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize, comptime more: u5) void {
    const spare: u5 = if (more == 0) 2 else 1;
    var mid: [64]i32 = undefined;
    for (0..8) |x| {
        var in: [8]i32 = undefined;
        for (&in, 0..) |*v, y| v.* = @as(i32, block[y * 8 + x]) *% quant[y * 8 + x];
        const column = turn(in, 13 - spare);
        for (column, 0..) |v, y| mid[y * 8 + x] = v;
    }
    for (0..8) |y| {
        const row = turn(mid[y * 8 ..][0..8].*, 16 + spare);
        for (row, out[y * stride ..][0..8]) |v, *o| o.* = @intCast(std.math.clamp(v +% (128 << more), 0, (256 << more) - 1) >> more);
    }
}

fn turn(in: [8]i32, comptime shift: u5) [8]i32 {
    const z1 = (in[2] +% in[6]) *% 4433;
    const even2 = z1 +% in[6] *% -15137;
    const even3 = z1 +% in[2] *% 6270;
    const even0 = (in[0] +% in[4]) *% 8192;
    const even1 = (in[0] -% in[4]) *% 8192;
    const a = [4]i32{ even0 +% even3, even1 +% even2, even1 -% even2, even0 -% even3 };
    const z5 = (in[7] +% in[3] +% in[5] +% in[1]) *% 9633;
    const p1 = (in[7] +% in[1]) *% -7373;
    const p2 = (in[5] +% in[3]) *% -20995;
    const p3 = (in[7] +% in[3]) *% -16069 +% z5;
    const p4 = (in[5] +% in[1]) *% -3196 +% z5;
    const b = [4]i32{
        in[1] *% 12299 +% p1 +% p4,
        in[3] *% 25172 +% p2 +% p3,
        in[5] *% 16819 +% p2 +% p4,
        in[7] *% 2446 +% p1 +% p3,
    };
    const half = @as(i32, 1) << (shift - 1);
    var out: [8]i32 = undefined;
    for (0..4) |i| {
        out[i] = (a[i] +% b[i] +% half) >> shift;
        out[7 - i] = (a[i] -% b[i] +% half) >> shift;
    }
    return out;
}

/// One output row of a component at the picture's own width.
fn wideRow(info: *const Info, c: *const Component, samples: []const u8, y: usize, out: []u8) void {
    const stride = c.across * 8;
    const plane = samples[c.samples..];
    if (info.max_h % c.h != 0 or info.max_v % c.v != 0) {
        // Three samples for two pixels and the like: the nearest one.
        const line = plane[@min(y * c.v / info.max_v, c.height - 1) * stride ..][0..c.width];
        for (out[0..info.width], 0..) |*o, x| o.* = line[@min(x * c.h / info.max_h, c.width - 1)];
        return;
    }
    const h = info.max_h / c.h;
    const v = info.max_v / c.v;
    const row = y / v;
    const here = plane[row * stride ..][0..c.width];
    const width = info.width;
    // The nearer of the other rows, the picture's edge standing for itself.
    const upper = y % v == 0;
    const other_row = if (upper) row -| 1 else @min(row + 1, c.height - 1);
    const other = plane[other_row * stride ..][0..c.width];
    if (h == 1 and v == 1) {
        @memcpy(out[0..width], here[0..width]);
    } else if (h == 2 and v == 1 and c.width > 2) {
        for (out[0..width], 0..) |*o, x| {
            const at = x / 2;
            const near = @as(u32, here[at]) * 3;
            o.* = @intCast(if (x % 2 == 0) (if (at == 0) here[0] else (near + here[at - 1] + 1) >> 2) else (if (at + 1 == c.width) here[at] else (near + here[at + 1] + 2) >> 2));
        }
    } else if (h == 1 and v == 2) {
        const bias: u32 = if (upper) 1 else 2;
        for (out[0..width], here[0..width], other[0..width]) |*o, a, b| o.* = @intCast((@as(u32, a) * 3 + b + bias) >> 2);
    } else if (h == 2 and v == 2 and c.width > 2) {
        var last: u32 = undefined;
        var this = @as(u32, here[0]) * 3 + other[0];
        for (0..c.width) |at| {
            const next = if (at + 1 < c.width) @as(u32, here[at + 1]) * 3 + other[at + 1] else this;
            const left = if (at == 0) this else last;
            out[at * 2] = @intCast((this * 3 + left + 8) >> 4);
            if (at * 2 + 1 < width) out[at * 2 + 1] = @intCast((this * 3 + next + 7) >> 4);
            last = this;
            this = next;
        }
    } else for (out[0..width], 0..) |*o, x| {
        o.* = here[x / h];
    }
}

fn fix(comptime x: comptime_float) comptime_int {
    return @intFromFloat(x * 65536 + 0.5);
}

fn writeRows(info: *const Info, parts: []const Component, samples: []const u8, color: Color, out: []u8) Error!void {
    var rows: [4][65536]u8 = undefined;
    const width: usize = info.width;
    for (0..info.height) |y| {
        for (parts, rows[0..parts.len]) |*c, *row| wideRow(info, c, samples, y, row);
        const line = out[y * width * 3 ..][0 .. width * 3];
        for (0..width) |x| {
            const o = line[x * 3 ..][0..3];
            const a = rows[0][x];
            if (color == .grey) {
                o.* = @splat(a);
                continue;
            }
            var rgb: [3]u8 = .{ a, rows[1][x], rows[2][x] };
            if (color == .ycc or color == .ycck) {
                const l: i32 = a;
                const cb = @as(i32, rows[1][x]) - 128;
                const cr = @as(i32, rows[2][x]) - 128;
                rgb = .{
                    clip(l + ((fix(1.40200) * cr + 32768) >> 16)),
                    clip(l + ((-fix(0.34414) * cb - fix(0.71414) * cr + 32768) >> 16)),
                    clip(l + ((fix(1.77200) * cb + 32768) >> 16)),
                };
            }
            if (color == .cmyk or color == .ycck) {
                // YCCK holds the colours inverted once more than CMYK does.
                const light: u32 = rows[3][x];
                for (&rgb) |*v| {
                    const ink: u32 = if (color == .ycck) v.* else 255 - @as(u32, v.*);
                    const product = ink * light + 128;
                    v.* = @intCast(light - (((product >> 8) + product) >> 8));
                }
            }
            o.* = rgb;
        }
    }
}

fn clip(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

test "headers that lie are refused" {
    try std.testing.expectError(error.NotJpeg, readInfo("GIF89a"));
    try std.testing.expectError(error.Truncated, readInfo("\xff\xd8\xff\xe0\x00\x10JF"));
    try std.testing.expectError(error.Corrupt, readInfo("\xff\xd8\xff\xc0\x00\x08\x08\x00\x10\x00\x10\x03"));
    try std.testing.expectError(error.Unsupported, readInfo("\xff\xd8\xff\xcb\x00\x0b\x08\x00\x10\x00\x10\x01\x01\x11\x00"));
}

const Samples = struct {
    var work: [192 << 10]u8 align(16) = undefined;
    var one: [227 * 149 * 3]u8 = undefined;
    var other: [227 * 149 * 3]u8 = undefined;
    var file: [16 << 10]u8 = undefined;

    /// Damage in many places: an error or a picture, never more than that.
    fn hurt(whole_file: []const u8, step: usize) !void {
        const info = try readInfo(whole_file);
        var cut: usize = 0;
        while (cut < whole_file.len) : (cut += step) {
            decode(whole_file[0..cut], &info, &work, &one) catch {};
            for ([_]u8{ 0, 0xff, 0x55 }) |v| {
                const bad = file[0..whole_file.len];
                @memcpy(bad, whole_file);
                bad[cut] = v;
                const said = readInfo(bad) catch continue;
                if (said.workBytes() > work.len or said.outBytes() > one.len) continue;
                decode(bad, &said, &work, &one) catch {};
            }
        }
    }
};

test "arithmetic codes give the pixels that Huffman codes give" {
    // The same coefficients: libjpeg-turbo's own tests turn one into the other.
    const S = Samples;
    const coded = @embedFile("samples/testimgari.jpg");
    const usual = @embedFile("samples/testimgint.jpg");
    const a = try readInfo(coded);
    const b = try readInfo(usual);
    try std.testing.expect(a.arithmetic and !b.arithmetic and a.width == 227 and a.height == 149);
    try decode(coded, &a, &S.work, &S.one);
    try decode(usual, &b, &S.work, &S.other);
    try std.testing.expectEqualSlices(u8, &S.other, &S.one);
    try S.hurt(coded, 41);
}

test "twelve bits a sample" {
    const S = Samples;
    const deep = @embedFile("samples/testorig12.jpg");
    const a = try readInfo(deep);
    try std.testing.expect(a.precision == 12 and a.width == 227 and a.height == 149);
    try decode(deep, &a, &S.work, &S.one);
    const usual = @embedFile("samples/testimgint.jpg");
    const b = try readInfo(usual);
    try decode(usual, &b, &S.work, &S.other);
    // The same photograph, saved twice with a little loss.
    var apart: u64 = 0;
    for (S.one, S.other) |x, y| apart += @abs(@as(i32, x) - y);
    try std.testing.expect(apart / S.one.len < 6);
    try S.hurt(deep, 97);
}

test "without loss: every way to tell a sample from its neighbours, 2 to 16 bits" {
    const S = Samples;
    const wide = 19;
    const high = 11;
    for ([_]u8{ 8, 12, 16, 3 }) |precision| for (1..8) |way| for ([_]bool{ false, true }) |parts| {
        var n: usize = 0;
        const Out = struct {
            fn put(at: *usize, bytes: []const u8) void {
                @memcpy(S.file[at.*..][0..bytes.len], bytes);
                at.* += bytes.len;
            }
        };
        Out.put(&n, "\xff\xd8\xff\xc3\x00\x0b");
        Out.put(&n, &.{ precision, 0, high, 0, wide, 1, 1, 0x11, 0 });
        // Seventeen lengths, each with a code of five bits.
        Out.put(&n, "\xff\xc4\x00\x24\x00\x00\x00\x00\x00\x11\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00");
        for (0..17) |i| Out.put(&n, &.{@as(u8, @intCast(i))});
        if (parts) Out.put(&n, &.{ 0xff, 0xdd, 0, 4, 0, 4 * wide });
        Out.put(&n, &.{ 0xff, 0xda, 0, 8, 1, 1, 0, @as(u8, @intCast(way)), 0, 0 });
        var picture: [high][wide]u16 = undefined;
        var state: u32 = 7;
        for (&picture) |*row| for (row) |*v| {
            state = state *% 1103515245 +% 12345;
            v.* = @intCast((state >> 8) & ((@as(u32, 1) << @intCast(precision)) - 1));
        };
        var hold: u64 = 0;
        var held: u32 = 0;
        for (0..high) |y| {
            const first = y == 0 or (parts and y % 4 == 0);
            if (first and y != 0) {
                if (held != 0) Out.put(&n, &.{@as(u8, @truncate((hold << @intCast(8 - held)) | (@as(u64, 0xff) >> @intCast(held))))});
                if (S.file[n - 1] == 0xff) Out.put(&n, "\x00");
                held = 0;
                Out.put(&n, &.{ 0xff, @as(u8, @intCast(0xd0 + y / 4 - 1)) });
            }
            for (0..wide) |x| {
                const v: i32 = picture[y][x];
                const left: i32 = if (x > 0) picture[y][x - 1] else 0;
                const up: i32 = if (y > 0) picture[y - 1][x] else 0;
                const corner: i32 = if (x > 0 and y > 0) picture[y - 1][x - 1] else 0;
                const told = if (first and x == 0) @as(i32, 1) << @intCast(precision - 1) else if (first) left else if (x == 0) up else switch (way) {
                    1 => left,
                    2 => up,
                    3 => corner,
                    4 => left + up - corner,
                    5 => left + ((up - corner) >> 1),
                    6 => up + ((left - corner) >> 1),
                    else => (left + up) >> 1,
                };
                // Differences count modulo 65536, from -32767 to 32768.
                var d = @mod(v - told, 65536);
                if (d > 32768) d -= 65536;
                const size: u32 = 32 - @clz(@abs(d));
                hold = (hold << 5) | size;
                held += 5;
                if (size != 0 and size != 16) {
                    const bits: u32 = @intCast(if (d > 0) d else d + (@as(i32, 1) << @intCast(size)) - 1);
                    hold = (hold << @intCast(size)) | bits;
                    held += size;
                }
                while (held >= 8) {
                    held -= 8;
                    const byte: u8 = @truncate(hold >> @intCast(held));
                    Out.put(&n, &.{byte});
                    if (byte == 0xff) Out.put(&n, "\x00");
                }
            }
        }
        if (held != 0) Out.put(&n, &.{@as(u8, @truncate((hold << @intCast(8 - held)) | (@as(u64, 0xff) >> @intCast(held))))});
        if (S.file[n - 1] == 0xff) Out.put(&n, "\x00");
        Out.put(&n, "\xff\xd9");
        const info = try readInfo(S.file[0..n]);
        try decode(S.file[0..n], &info, &S.work, S.one[0 .. wide * high * 3]);
        for (picture, 0..) |row, y| for (row, 0..) |v, x| {
            const want: u32 = if (precision >= 8) v >> @intCast(precision - 8) else (@as(u32, v) * 255 + 3) / 7;
            try std.testing.expectEqual(@as(u8, @intCast(want)), S.one[(y * wide + x) * 3]);
        };
        var kept: [4096]u8 = undefined;
        @memcpy(kept[0..n], S.file[0..n]);
        if (way == 5) try S.hurt(kept[0..n], 7);
    };
}

test "a height that comes behind the first scan" {
    const S = Samples;
    const usual = @embedFile("samples/testimgint.jpg");
    const from = std.mem.indexOf(u8, usual, "\xff\xc0").? + 5;
    const end = usual.len - 2;
    const late = S.file[8 << 10 ..][0 .. usual.len + 6];
    @memcpy(late[0..end], usual[0..end]);
    @memset(late[from..][0..2], 0);
    @memcpy(late[end..], "\xff\xdc\x00\x04\x00\x95\xff\xd9");
    const a = try readInfo(late);
    try std.testing.expectEqual(149, a.height);
    try decode(late, &a, &S.work, &S.one);
    const b = try readInfo(usual);
    try decode(usual, &b, &S.work, &S.other);
    try std.testing.expectEqualSlices(u8, &S.other, &S.one);
}
