//! WebP's pictures without loss (VP8L), after RFC 9649, section 3. The masks
//! of its pictures with loss are stored in the same way.
//!
//! No heap. Bytes are untrusted: what makes no sense is an error, and the
//! memory for codes has a limit that sound files stay far below.
const std = @import("std");

pub const Error = error{ Corrupt, Truncated, NoRoom };

/// Pieces of the memory that the caller gave.
pub const Room = struct {
    bytes: []u8,

    pub fn take(r: *Room, comptime T: type, n: usize) Error![]T {
        const skip = std.mem.alignForward(usize, @intFromPtr(r.bytes.ptr), 8) - @intFromPtr(r.bytes.ptr);
        const need = std.math.mul(usize, n, @sizeOf(T)) catch return error.NoRoom;
        if (r.bytes.len < skip or r.bytes.len - skip < need) return error.NoRoom;
        const out: [*]T = @ptrCast(@alignCast(r.bytes[skip..].ptr));
        r.bytes = r.bytes[skip + need ..];
        return out[0..n];
    }
};

fn ceil(n: usize, shift: u5) usize {
    return (n + (@as(usize, 1) << shift) - 1) >> shift;
}
/// Tiles are 4 by 4 pixels at least.
fn tilesOf(width: usize, height: usize) usize {
    return ceil(width, 2) * ceil(height, 2);
}
fn groupsOf(len: usize) usize {
    // Five codes take 20 bits at least.
    return @min(1 << 16, len * 8 / 20 + 1);
}
fn symbolsOf(len: usize) usize {
    return 2 * len + (1 << 16);
}

/// Bytes `decode` takes from its room, for a stream of `len` bytes.
pub fn workBytes(width: usize, height: usize, len: usize) usize {
    return 3 * tilesOf(width, height) * 4 + (256 + cache_most) * 4 + groupsOf(len) * @sizeOf(Group) + symbolsOf(len) * 2 + tables_most * 256 * 2 + 16 * 8;
}

/// The lowest bit of a byte comes first.
const Bits = struct {
    data: []const u8,
    /// In bits.
    at: usize = 0,

    /// At least 57 bits; nothing follows the end but zeros.
    inline fn peek(b: *const Bits) u64 {
        const i = b.at >> 3;
        const word = if (i + 8 <= b.data.len) std.mem.readInt(u64, b.data[i..][0..8], .little) else b.tail(i);
        return word >> @intCast(b.at & 7);
    }
    fn tail(b: *const Bits, from: usize) u64 {
        var word: u64 = 0;
        var i = b.data.len;
        while (i > from) {
            i -= 1;
            word = (word << 8) | b.data[i];
        }
        return word;
    }
    fn take(b: *Bits, n: u5) u32 {
        const x: u32 = @intCast(b.peek() & ((@as(u64, 1) << n) - 1));
        b.at += n;
        return x;
    }
    fn over(b: *const Bits) bool {
        return b.at > b.data.len * 8;
    }
};

const cache_most = 1 << 11;
const no_table = std.math.maxInt(u16);
/// So many codes get a table for their short words; others are read bit by bit.
const tables_most = 2560;

const Code = struct {
    /// Where its symbols lie, those with the shortest words first.
    first: u32 = 0,
    /// Words of each length. A symbol that is alone takes no bits: then
    /// counts[0] is 1.
    counts: [16]u16 = @splat(0),
    table: u16 = no_table,
};
/// Green with lengths and the cache, red, blue, alpha, distances.
const Group = [5]Code;

const Codes = struct {
    symbols: []u16,
    used: usize = 0,
    /// For the next 8 bits: symbol and, above it, the length of its word.
    fast: []u16,
    tables: usize = 0,

    fn build(t: *Codes, lengths: []const u8) Error!Code {
        var c: Code = .{ .first = @intCast(t.used) };
        for (lengths) |l| if (l != 0) {
            c.counts[l] += 1;
        };
        var total: usize = 0;
        var left: i64 = 1;
        for (c.counts[1..]) |n| {
            total += n;
            left = left * 2 - n;
        }
        if (total == 0) return error.Corrupt;
        if (t.symbols.len - t.used < total) return error.NoRoom;
        const own = t.symbols[t.used..][0..total];
        t.used += total;
        var at: [17]usize = @splat(0);
        for (1..16) |l| at[l + 1] = at[l] + c.counts[l];
        for (lengths, 0..) |l, symbol| if (l != 0) {
            own[at[l]] = @intCast(symbol);
            at[l] += 1;
        };
        if (total == 1) {
            c.counts = @splat(0);
            c.counts[0] = 1;
            return c;
        }
        // The words must fill the tree. One that is overfull somewhere cannot
        // come back to 0.
        if (left != 0) return error.Corrupt;
        if (t.tables == tables_most) return c;
        const table = t.fast[t.tables * 256 ..][0..256];
        c.table = @intCast(t.tables);
        t.tables += 1;
        @memset(table, 0);
        var word: u32 = 0;
        var k: usize = 0;
        for (1..9) |l| {
            for (0..c.counts[l]) |_| {
                var i: usize = @bitReverse(@as(u8, @intCast(word))) >> @intCast(8 - l);
                while (i < 256) : (i += @as(usize, 1) << @intCast(l)) table[i] = own[k] | (@as(u16, @intCast(l)) << 12);
                word += 1;
                k += 1;
            }
            word <<= 1;
        }
        return c;
    }
    inline fn next(t: *const Codes, c: *const Code, b: *Bits) Error!u32 {
        if (c.counts[0] != 0) return t.symbols[c.first];
        const bits = b.peek();
        if (c.table != no_table) {
            const e = t.fast[@as(usize, c.table) * 256 + @as(usize, @intCast(bits & 255))];
            if (e != 0) {
                b.at += e >> 12;
                return e & 0xfff;
            }
        }
        return t.slow(c, b, bits);
    }
    fn slow(t: *const Codes, c: *const Code, b: *Bits, bits: u64) Error!u32 {
        var word: u32 = 0;
        // The first word of this length, and its symbol.
        var low: u32 = 0;
        var at: u32 = c.first;
        for (1..16) |l| {
            word |= @intCast((bits >> @intCast(l - 1)) & 1);
            const n = c.counts[l];
            if (word - low < n) {
                b.at += l;
                return t.symbols[at + word - low];
            }
            at += n;
            low = (low + n) << 1;
            word <<= 1;
        }
        return error.Corrupt;
    }
    /// The next code of the stream, for so many symbols.
    fn read(t: *Codes, b: *Bits, size: usize) Error!Code {
        var room: [280 + cache_most]u8 = undefined;
        const lengths = room[0..size];
        @memset(lengths, 0);
        if (b.take(1) == 1) {
            const two = b.take(1) == 1;
            const wide = b.take(1) == 1;
            const first = b.take(if (wide) 8 else 1);
            const second = if (two) b.take(8) else first;
            if (first >= size or second >= size) return error.Corrupt;
            lengths[first] = 1;
            lengths[second] = 1;
            return t.build(lengths);
        }
        const order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
        var own: [19]u8 = @splat(0);
        const given = 4 + b.take(4);
        for (order[0..given]) |i| own[i] = @intCast(b.take(3));
        // This code is only needed until the next is built.
        const used = t.used;
        const tables = t.tables;
        const code = try t.build(&own);
        t.used = used;
        t.tables = tables;
        var left: usize = size;
        if (b.take(1) == 1) {
            const n: u5 = @intCast(2 + 2 * b.take(3));
            left = 2 + b.take(n);
            if (left > size) return error.Corrupt;
        }
        var last: u8 = 8;
        var i: usize = 0;
        while (i < size and left > 0) : (left -= 1) {
            const symbol = try t.next(&code, b);
            if (symbol < 16) {
                lengths[i] = @intCast(symbol);
                if (symbol != 0) last = @intCast(symbol);
                i += 1;
                continue;
            }
            const n: usize = switch (symbol) {
                16 => 3 + b.take(2),
                17 => 3 + b.take(3),
                else => 11 + b.take(7),
            };
            if (n > size - i) return error.Corrupt;
            @memset(lengths[i..][0..n], if (symbol == 16) last else 0);
            i += n;
        }
        return t.build(lengths);
    }
};

/// The pixels that the first distances mean: columns to the left, and rows up.
const near = [120][2]i8{
    .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 }, .{ -1, 1 }, .{ 0, 2 }, .{ 2, 0 }, .{ 1, 2 }, .{ -1, 2 }, .{ 2, 1 }, .{ -2, 1 },
    .{ 2, 2 }, .{ -2, 2 }, .{ 0, 3 }, .{ 3, 0 }, .{ 1, 3 }, .{ -1, 3 }, .{ 3, 1 }, .{ -3, 1 }, .{ 2, 3 }, .{ -2, 3 },
    .{ 3, 2 }, .{ -3, 2 }, .{ 0, 4 }, .{ 4, 0 }, .{ 1, 4 }, .{ -1, 4 }, .{ 4, 1 }, .{ -4, 1 }, .{ 3, 3 }, .{ -3, 3 },
    .{ 2, 4 }, .{ -2, 4 }, .{ 4, 2 }, .{ -4, 2 }, .{ 0, 5 }, .{ 3, 4 }, .{ -3, 4 }, .{ 4, 3 }, .{ -4, 3 }, .{ 5, 0 },
    .{ 1, 5 }, .{ -1, 5 }, .{ 5, 1 }, .{ -5, 1 }, .{ 2, 5 }, .{ -2, 5 }, .{ 5, 2 }, .{ -5, 2 }, .{ 4, 4 }, .{ -4, 4 },
    .{ 3, 5 }, .{ -3, 5 }, .{ 5, 3 }, .{ -5, 3 }, .{ 0, 6 }, .{ 6, 0 }, .{ 1, 6 }, .{ -1, 6 }, .{ 6, 1 }, .{ -6, 1 },
    .{ 2, 6 }, .{ -2, 6 }, .{ 6, 2 }, .{ -6, 2 }, .{ 4, 5 }, .{ -4, 5 }, .{ 5, 4 }, .{ -5, 4 }, .{ 3, 6 }, .{ -3, 6 },
    .{ 6, 3 }, .{ -6, 3 }, .{ 0, 7 }, .{ 7, 0 }, .{ 1, 7 }, .{ -1, 7 }, .{ 5, 5 }, .{ -5, 5 }, .{ 7, 1 }, .{ -7, 1 },
    .{ 4, 6 }, .{ -4, 6 }, .{ 6, 4 }, .{ -6, 4 }, .{ 2, 7 }, .{ -2, 7 }, .{ 7, 2 }, .{ -7, 2 }, .{ 3, 7 }, .{ -3, 7 },
    .{ 7, 3 }, .{ -7, 3 }, .{ 5, 6 }, .{ -5, 6 }, .{ 6, 5 }, .{ -6, 5 }, .{ 8, 0 }, .{ 4, 7 }, .{ -4, 7 }, .{ 7, 4 },
    .{ -7, 4 }, .{ 8, 1 }, .{ 8, 2 }, .{ 6, 6 }, .{ -6, 6 }, .{ 8, 3 }, .{ 5, 7 }, .{ -5, 7 }, .{ 7, 5 }, .{ -7, 5 },
    .{ 8, 4 }, .{ 6, 7 }, .{ -6, 7 }, .{ 7, 6 }, .{ -7, 6 }, .{ 8, 5 }, .{ 7, 7 }, .{ -7, 7 }, .{ 8, 6 }, .{ 8, 7 },
};

const Reader = struct {
    b: Bits,
    codes: Codes,
    groups: []Group,
    cache: []u32,

    /// A length or a distance.
    fn value(r: *Reader, prefix: u32) u32 {
        if (prefix < 4) return prefix + 1;
        const extra: u5 = @intCast((prefix - 2) >> 1);
        return ((2 + (prefix & 1)) << extra) + r.b.take(extra) + 1;
    }
    /// One picture's pixels as they are stored. `tiles` is room for the numbers
    /// of the groups; only the main picture has several.
    fn image(r: *Reader, out: []u32, width: usize, tiles: ?[]u32) Error!void {
        const height = out.len / width;
        var cache_bits: u5 = 0;
        if (r.b.take(1) == 1) {
            cache_bits = @intCast(r.b.take(4));
            if (cache_bits < 1 or cache_bits > 11) return error.Corrupt;
        }
        var groups: usize = 1;
        var shift: u5 = 0;
        var across: usize = 0;
        var which: []const u32 = &.{};
        if (tiles) |room| if (r.b.take(1) == 1) {
            shift = @intCast(r.b.take(3) + 2);
            across = ceil(width, shift);
            const own = room[0 .. across * ceil(height, shift)];
            try r.image(own, across, null);
            for (own) |*x| {
                x.* = (x.* >> 8) & 0xffff;
                groups = @max(groups, x.* + 1);
            }
            which = own;
        };
        if (groups > r.groups.len) return error.Corrupt;
        r.codes.used = 0;
        r.codes.tables = 0;
        const cached: usize = if (cache_bits == 0) 0 else @as(usize, 1) << cache_bits;
        for (r.groups[0..groups]) |*g| {
            for (g, [_]usize{ 280 + cached, 256, 256, 256, 40 }) |*c, size| c.* = try r.codes.read(&r.b, size);
            if (r.b.over()) return error.Truncated;
        }
        const cache = r.cache[0..cached];
        @memset(cache, 0);
        const spread: u5 = if (cache_bits == 0) 0 else @intCast(@as(u32, 32) - cache_bits);
        const t = &r.codes;
        var g = &r.groups[0];
        var i: usize = 0;
        var x: usize = 0;
        var y: usize = 0;
        const inside = (@as(usize, 1) << shift) - 1;
        var jumped = true;
        while (i < out.len) {
            if (which.len > 0 and (jumped or x & inside == 0)) g = &r.groups[which[(y >> shift) * across + (x >> shift)]];
            jumped = false;
            const green = try t.next(&g[0], &r.b);
            if (green >= 256 and green < 280) {
                const length = r.value(green - 256);
                const far = r.value(try t.next(&g[4], &r.b));
                const back: usize = if (far > 120) far - 120 else blk: {
                    const at = near[far - 1];
                    break :blk @intCast(@max(1, at[0] + at[1] * @as(isize, @intCast(width))));
                };
                if (back > i or length > out.len - i) return error.Corrupt;
                for (0..length) |_| {
                    const v = out[i - back];
                    out[i] = v;
                    i += 1;
                    if (cached > 0) cache[(v *% 0x1e35a7bd) >> spread] = v;
                }
                x += length;
                y += x / width;
                x %= width;
                jumped = true;
                if (r.b.over()) return error.Truncated;
                continue;
            }
            const v = if (green >= 280) cache[green - 280] else blk: {
                const red = try t.next(&g[1], &r.b);
                const blue = try t.next(&g[2], &r.b);
                const alpha = try t.next(&g[3], &r.b);
                break :blk (alpha << 24) | (red << 16) | (green << 8) | blue;
            };
            out[i] = v;
            i += 1;
            if (cached > 0) cache[(v *% 0x1e35a7bd) >> spread] = v;
            x += 1;
            if (x == width) {
                x = 0;
                y += 1;
                if (r.b.over()) return error.Truncated;
            }
        }
        if (r.b.over()) return error.Truncated;
    }
};

const Transform = struct {
    kind: enum(u2) { predictor, color, green, index },
    shift: u5 = 0,
    /// Of the picture that it makes.
    width: usize,
    data: []const u32 = &.{},
};

/// Pixels as alpha, red, green, blue from the highest byte. `data` begins with
/// the transforms, after what `sizeOf` reads.
pub fn decode(data: []const u8, width: usize, height: usize, room: *Room, out: []u32) Error!void {
    std.debug.assert(out.len == width * height);
    const most = tilesOf(width, height);
    const tiles = try room.take(u32, most);
    var r: Reader = .{
        .b = .{ .data = data },
        .codes = .{ .symbols = try room.take(u16, symbolsOf(data.len)), .fast = try room.take(u16, tables_most * 256) },
        .groups = try room.take(Group, groupsOf(data.len)),
        .cache = try room.take(u32, cache_most),
    };
    var list: [4]Transform = undefined;
    var n: usize = 0;
    var seen: [4]bool = @splat(false);
    var now = width;
    while (r.b.take(1) == 1) {
        const which = r.b.take(2);
        if (seen[which]) return error.Corrupt;
        seen[which] = true;
        var t: Transform = .{ .kind = @enumFromInt(which), .width = now };
        switch (t.kind) {
            .predictor, .color => {
                t.shift = @intCast(r.b.take(3) + 2);
                const across = ceil(now, t.shift);
                const own = try room.take(u32, across * ceil(height, t.shift));
                try r.image(own, across, null);
                t.data = own;
            },
            .green => {},
            .index => {
                const size = r.b.take(8) + 1;
                // An index beyond the colours means nothing: see-through black.
                const own = try room.take(u32, 256);
                @memset(own, 0);
                try r.image(own[0..size], size, null);
                for (1..size) |i| own[i] = add(own[i], own[i - 1]);
                t.data = own;
                t.shift = if (size <= 2) 3 else if (size <= 4) 2 else if (size <= 16) 1 else 0;
                now = ceil(now, t.shift);
            },
        }
        list[n] = t;
        n += 1;
    }
    try r.image(out[0 .. now * height], now, tiles);
    while (n > 0) {
        n -= 1;
        undo(&list[n], height, out);
    }
}

fn undo(t: *const Transform, height: usize, out: []u32) void {
    const w = t.width;
    const across = ceil(w, t.shift);
    const pixels = out[0 .. w * height];
    switch (t.kind) {
        .green => for (pixels) |*p| {
            const green = (p.* >> 8) & 255;
            p.* = add(p.*, (green << 16) | green);
        },
        .color => for (0..height) |y| for (0..w) |x| {
            const p = &pixels[y * w + x];
            const by = t.data[(y >> t.shift) * across + (x >> t.shift)];
            const green = p.* >> 8;
            const red = ((p.* >> 16) +% delta(by, green)) & 255;
            const blue = (p.* +% delta(by >> 8, green) +% delta(by >> 16, red)) & 255;
            p.* = (p.* & 0xff00ff00) | (red << 16) | blue;
        },
        .predictor => for (0..height) |y| for (0..w) |x| {
            const i = y * w + x;
            const from = if (y == 0) (if (x == 0) 0xff000000 else pixels[i - 1]) else if (x == 0) pixels[i - w] else predict((t.data[(y >> t.shift) * across + (x >> t.shift)] >> 8) & 15, pixels[i - 1], pixels[i - w - 1], pixels[i - w], pixels[i - w + 1]);
            pixels[i] = add(pixels[i], from);
        },
        // From the end, so that nothing is lost before it is read.
        .index => {
            const each = @as(usize, 1) << t.shift;
            const bits: u5 = @intCast(@as(u32, 8) >> @as(u5, t.shift));
            const mask = (@as(u32, 1) << bits) - 1;
            var y = height;
            while (y > 0) {
                y -= 1;
                var k = across;
                while (k > 0) {
                    k -= 1;
                    const all = (out[y * across + k] >> 8) & 255;
                    var j: usize = @min(each, w - k * each);
                    while (j > 0) {
                        j -= 1;
                        out[y * w + k * each + j] = t.data[(all >> @intCast(j * bits)) & mask];
                    }
                }
            }
        },
    }
}
/// Sums of the four bytes, each by itself.
inline fn add(a: u32, b: u32) u32 {
    const odd: u32 = 0xff00ff00;
    return (((a & odd) +% (b & odd)) & odd) | (((a & ~odd) +% (b & ~odd)) & ~odd);
}
inline fn mean(a: u32, b: u32) u32 {
    return (a & b) + (((a ^ b) & 0xfefefefe) >> 1);
}
inline fn delta(by: u32, c: u32) u32 {
    const x: i32 = @as(i8, @bitCast(@as(u8, @truncate(by))));
    const y: i32 = @as(i8, @bitCast(@as(u8, @truncate(c))));
    return @bitCast((x * y) >> 5);
}
inline fn part(x: u32, k: usize) i32 {
    return @intCast((x >> @intCast(8 * k)) & 255);
}
fn predict(mode: u32, left: u32, corner: u32, top: u32, right: u32) u32 {
    return switch (mode) {
        1 => left,
        2 => top,
        3 => right,
        4 => corner,
        5 => mean(mean(left, right), top),
        6 => mean(left, corner),
        7 => mean(left, top),
        8 => mean(corner, top),
        9 => mean(top, right),
        10 => mean(mean(left, corner), mean(top, right)),
        11 => blk: {
            // left + top - corner lies as far from left as top does from corner.
            var to_left: u32 = 0;
            var to_top: u32 = 0;
            for (0..4) |k| {
                to_left += @abs(part(top, k) - part(corner, k));
                to_top += @abs(part(left, k) - part(corner, k));
            }
            break :blk if (to_left < to_top) left else top;
        },
        12 => blk: {
            var out: u32 = 0;
            for (0..4) |k| out |= clamp(part(left, k) + part(top, k) - part(corner, k)) << @intCast(8 * k);
            break :blk out;
        },
        13 => blk: {
            const both = mean(left, top);
            var out: u32 = 0;
            for (0..4) |k| out |= clamp(part(both, k) + @divTrunc(part(both, k) - part(corner, k), 2)) << @intCast(8 * k);
            break :blk out;
        },
        else => 0xff000000,
    };
}
inline fn clamp(x: i32) u32 {
    return @intCast(std.math.clamp(x, 0, 255));
}

/// The first five bytes of a VP8L chunk.
pub const Size = struct { width: u32, height: u32, alpha: bool };
pub fn sizeOf(data: []const u8) Error!Size {
    if (data.len < 5) return error.Truncated;
    if (data[0] != 0x2f) return error.Corrupt;
    const all = std.mem.readInt(u32, data[1..5], .little);
    if (all >> 29 != 0) return error.Corrupt;
    return .{ .width = (all & 0x3fff) + 1, .height = ((all >> 14) & 0x3fff) + 1, .alpha = (all >> 28) & 1 == 1 };
}
