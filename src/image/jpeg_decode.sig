//! JPEG stills into packed RGB: baseline, extended and progressive (ITU-T
//! T.81), Huffman coded, 8 bits a sample; grey, YCbCr, RGB, CMYK and YCCK.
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
    /// Arithmetic coding, lossless, 12 bits, odd subsampling.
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
    /// A scan gave it its DC values.
    seen: bool = false,
};

pub const Info = struct {
    width: u32,
    height: u32,
    progressive: bool,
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
            0xc0, 0xc1, 0xc2 => return frame(s.body, s.marker == 0xc2),
            0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return error.Unsupported,
            0xd9, 0xda => return error.Corrupt,
            else => {},
        }
    }
}

fn frame(body: []const u8, progressive: bool) Error!Info {
    if (body.len < 6) return error.Corrupt;
    if (body[0] != 8) return error.Unsupported;
    var info: Info = .{ .height = be16(body, 1), .width = be16(body, 3), .progressive = progressive, .components = body[5], .parts = @splat(.{}), .max_h = 1, .max_v = 1, .blocks = 0 };
    // A height of zero is given after the first scan: nobody writes that.
    if (info.width == 0 or info.height == 0) return error.Unsupported;
    const n = info.components;
    if (n != 1 and n != 3 and n != 4) return error.Unsupported;
    if (body.len < 6 + @as(usize, n) * 3) return error.Corrupt;
    var in_mcu: u32 = 0;
    for (info.parts[0..n], 0..) |*c, i| {
        const b = body[6 + i * 3 ..][0..3];
        c.* = .{ .id = b[0], .h = b[1] >> 4, .v = b[1] & 15, .table = b[2] };
        for (info.parts[0..i]) |other| if (other.id == c.id) return error.Corrupt;
        if (c.h == 0 or c.h > 4 or c.v == 0 or c.v > 4 or c.table > 3) return error.Corrupt;
        in_mcu += c.h * c.v;
        info.max_h = @max(info.max_h, c.h);
        info.max_v = @max(info.max_v, c.v);
    }
    if (n > 1 and in_mcu > 10) return error.Corrupt;
    const mcus_across = ceil(info.width, 8 * info.max_h);
    const mcus_down = ceil(info.height, 8 * info.max_v);
    for (info.parts[0..n]) |*c| {
        if (info.max_h % c.h != 0 or info.max_v % c.v != 0) return error.Unsupported;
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
    var scan: Scan = .{ .first = 0, .last = 63, .high = 0, .low = 0, .bits = undefined };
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
                    if (needs_dc and !scan.dc[table[0]].set) return error.Corrupt;
                    if (scan.last != 0 and !scan.ac[table[1]].set) return error.Corrupt;
                    if (!c.seen) {
                        if (scan.first != 0 or !quant_set[c.table]) return error.Corrupt;
                        own_quant[(@intFromPtr(c) - @intFromPtr(parts.ptr)) / @sizeOf(Component)] = quant[c.table];
                        c.seen = true;
                    }
                }
                scan.bits = .{ .data = data, .at = at };
                try readScan(&scan, info, chosen[0..n], tables[0..n], restart, coefficients);
                at = scan.bits.at;
                // Bytes between the scan and the next marker are nobody's.
                while (at < data.len and !(data[at] == 0xff and at + 1 < data.len and data[at + 1] != 0 and data[at + 1] != 0xff)) at += 1;
            },
            else => {},
        }
    }
    if (!whole(parts)) return error.Truncated;
    for (parts, own_quant[0..parts.len]) |*c, *q| render(c, q, coefficients, samples);
    const color: Color = switch (info.components) {
        1 => .grey,
        3 => if (jfif) .ycc else if (adobe) |transform| (if (transform == 0) .rgb else .ycc) else if (parts[0].id == 'R' and parts[1].id == 'G' and parts[2].id == 'B') .rgb else .ycc,
        else => if (adobe != null and adobe.? == 2) .ycck else .cmyk,
    };
    try writeRows(info, parts, samples, color, out);
}

fn whole(parts: []const Component) bool {
    for (parts) |c| if (!c.seen) return false;
    return true;
}

fn readScan(scan: *Scan, info: *const Info, chosen: []const *Component, tables: []const [2]u8, restart: u32, coefficients: []i16) Error!void {
    for (chosen) |c| c.dc = 0;
    scan.run = 0;
    const alone = chosen.len == 1;
    const across = if (alone) chosen[0].own_across else ceil(info.width, 8 * info.max_h);
    const down = if (alone) chosen[0].own_down else ceil(info.height, 8 * info.max_v);
    var left = restart;
    var next_restart: u8 = 0;
    for (0..down) |y| for (0..across) |x| {
        if (restart != 0 and left == 0) {
            try resync(&scan.bits, next_restart);
            next_restart = (next_restart + 1) & 7;
            for (chosen) |c| c.dc = 0;
            scan.run = 0;
            left = restart;
        }
        left -%= 1;
        for (chosen, tables) |c, table| {
            const h = if (alone) 1 else c.h;
            const v = if (alone) 1 else c.v;
            for (0..v) |by| for (0..h) |bx| {
                const block = coefficients[c.coefficients + ((y * v + by) * c.across + x * h + bx) * 64 ..][0..64];
                try readBlock(scan, info.progressive, c, &scan.dc[table[0]], &scan.ac[table[1]], block);
            };
        }
        if (scan.bits.overrun()) return error.Truncated;
    };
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
            if (size > 11) return error.Corrupt;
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
        if (k > scan.last or size > 10) return error.Corrupt;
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

fn render(c: *const Component, quant: *const [64]u16, coefficients: []const i16, samples: []u8) void {
    const stride = c.across * 8;
    const plane = samples[c.samples..][0 .. stride * c.down * 8];
    for (0..c.own_down) |y| for (0..c.own_across) |x| {
        inverse(coefficients[c.coefficients + (y * c.across + x) * 64 ..][0..64], quant, plane[y * 8 * stride + x * 8 ..], stride);
    };
}

/// jidctint.c, jpeg_idct_islow: 13 bits of constants, 2 more in pass one.
fn inverse(block: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    var mid: [64]i32 = undefined;
    for (0..8) |x| {
        var in: [8]i32 = undefined;
        for (&in, 0..) |*v, y| v.* = @as(i32, block[y * 8 + x]) *% quant[y * 8 + x];
        const column = turn(in, 11);
        for (column, 0..) |v, y| mid[y * 8 + x] = v;
    }
    for (0..8) |y| {
        const row = turn(mid[y * 8 ..][0..8].*, 18);
        for (row, out[y * stride ..][0..8]) |v, *o| o.* = @intCast(std.math.clamp(v +% 128, 0, 255));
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
    try std.testing.expectError(error.Unsupported, readInfo("\xff\xd8\xff\xc9\x00\x0b\x08\x00\x10\x00\x10\x01\x01\x11\x00"));
}
