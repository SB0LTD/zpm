//! MPEG audio layer III ("MP3", versions 1, 2 and 2.5) to samples, written
//! after the standard (ISO 11172-3, 13818-3). Broken data only sounds wrong.
//! Not here: "free format". No allocator.
const std = @import("std");

pub const most = 1152;

pub const Head = struct {
    /// Bytes of the frame.
    size: u32,
    rate: u32,
    channels: u8,
    v1: bool,
    /// Of the tables of bands.
    row: u8,
    ms: bool,
    intensity: bool,
    crc: bool,

    pub fn samples(h: *const Head) u32 {
        return if (h.v1) 1152 else 576;
    }
    fn sideBytes(h: *const Head) usize {
        return if (h.v1) (if (h.channels == 1) 17 else 32) else if (h.channels == 1) 9 else 17;
    }
    fn body(h: *const Head) usize {
        return if (h.crc) 6 else 4;
    }
};
pub fn head(b: []const u8) ?Head {
    if (b.len < 4 or b[0] != 0xFF or b[1] & 0xE0 != 0xE0 or (b[1] >> 1) & 3 != 1) return null;
    const version = (b[1] >> 3) & 3;
    const speed: usize = b[2] >> 4;
    const r: usize = (b[2] >> 2) & 3;
    if (version == 1 or speed == 0 or speed == 15 or r == 3) return null;
    const v1 = version == 3;
    const kb: u32 = if (v1) ([_]u16{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 })[speed] else ([_]u16{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 })[speed];
    const rate = ([_]u32{ 44100, 48000, 32000 })[r] >> (if (v1) 0 else if (version == 2) 1 else 2);
    const pad: u32 = (b[2] >> 1) & 1;
    const joint = b[3] >> 6 == 1;
    return .{
        .size = (if (v1) @as(u32, 144) else 72) * kb * 1000 / rate + pad,
        .rate = rate,
        .channels = if (b[3] >> 6 == 3) 1 else 2,
        .v1 = v1,
        .row = @intCast(if (v1) 5 + r else if (version == 2) 2 + r else r / 2),
        .ms = joint and b[3] & 0x20 != 0,
        .intensity = joint and b[3] & 0x10 != 0,
        .crc = b[1] & 1 == 0,
    };
}

/// Bytes of the tag (ID3v2) at the beginning of `b`, 0: there is none. It may
/// be longer than `b`, of which ten bytes are looked at.
pub fn tagSize(b: []const u8) usize {
    if (b.len < 10 or !std.mem.eql(u8, b[0..3], "ID3")) return 0;
    const n = (@as(usize, b[6] & 127) << 21) | (@as(usize, b[7] & 127) << 14) | (@as(usize, b[8] & 127) << 7) | (b[9] & 127);
    return 10 + n + (if (b[5] & 0x10 != 0) @as(usize, 10) else 0);
}

/// Where the sound of a file begins.
pub const Start = struct {
    /// Its first frame, behind one that only tells about the others.
    at: usize,
    head: Head,
    /// Samples that the encoder put before and behind the sound.
    gap: ?[2]u32 = null,
    /// How many frames there are, when the file says so.
    frames: ?u32 = null,

    /// `b` begins behind the tags. `whole`: it is all there is.
    pub fn find(b: []const u8, whole: bool) ?Start {
        // Two in a row are no chance.
        const end = @min(b.len, 1 << 18);
        var i: usize = 0;
        const first = while (i < end) : (i += 1) {
            const h = head(b[i..]) orelse continue;
            const next = i + h.size;
            if (next == b.len and whole) break h;
            if (next < b.len) if (head(b[next..])) |k| if (k.rate == h.rate and k.v1 == h.v1) break h;
        } else return null;
        var s: Start = .{ .at = i, .head = first };
        const p = i + first.body() + first.sideBytes();
        if (p + 4 <= b.len and (std.mem.eql(u8, b[p..][0..4], "Xing") or std.mem.eql(u8, b[p..][0..4], "Info"))) {
            if (p + 8 <= b.len) {
                const has = b[p + 7];
                if (has & 1 != 0 and p + 12 <= b.len) s.frames = std.mem.readInt(u32, b[p + 8 ..][0..4], .big);
                var q = p + 8;
                for ([_]usize{ 4, 4, 100, 4 }, 0..) |l, k| if ((has >> @as(u3, @intCast(k))) & 1 != 0) {
                    q += l;
                };
                if (q + 24 <= b.len and q + 24 <= i + first.size) {
                    const x = std.mem.readInt(u24, b[q + 21 ..][0..3], .big);
                    if (x != 0) s.gap = .{ x >> 12, x & 0xFFF };
                }
            }
            s.at += first.size;
        } else if (i + 54 <= b.len and std.mem.eql(u8, b[i + 36 ..][0..4], "VBRI")) {
            s.frames = std.mem.readInt(u32, b[i + 50 ..][0..4], .big);
            s.at += first.size;
        }
        return s;
    }
};

/// Where the frames of a file are, and how much of them is sound.
pub const File = struct {
    b: []const u8,
    at: []u32,
    head: Head,
    /// Samples of the decoder that come before the sound.
    skip: u32 = 0,
    samples: u64,

    /// Frames that so many bytes can hold at most.
    pub fn roomFor(bytes: usize) usize {
        return bytes / 24 + 2;
    }
    /// `room`: `roomFor(b.len)` places. Null: no MP3.
    pub fn open(b: []const u8, room: []u32) ?File {
        var i: usize = 0;
        while (true) {
            const n = tagSize(b[i..]);
            if (n == 0) break;
            i = @min(b.len, i + n);
        }
        const s = Start.find(b[i..], true) orelse return null;
        const first = s.head;
        const gap = s.gap;
        i += s.at;
        var f = File{ .b = b, .at = room[0..0], .head = first, .samples = 0 };
        var n: usize = 0;
        while (i + 4 <= b.len and n < room.len) {
            const h = head(b[i..]);
            if (h == null or h.?.rate != first.rate or h.?.v1 != first.v1) {
                i += 1;
                continue;
            }
            // (the end of a file is often cut off)
            if (i + h.?.size > b.len + 4) break;
            room[n] = @intCast(i);
            n += 1;
            i += h.?.size;
        }
        if (n == 0) return null;
        f.at = room[0..n];
        const all = @as(u64, n) * first.samples();
        f.samples = all;
        if (gap) |g| if (all > g[0] + g[1]) {
            f.skip = g[0] + 529;
            f.samples = @min(all - g[0] - g[1], all -| f.skip);
        };
        return f;
    }
    pub fn frame(f: *const File, i: usize) []const u8 {
        const b = f.b[f.at[i]..];
        return b[0..@min(b.len, head(b).?.size)];
    }
    /// The frame to begin with so that frame `i` is right: some hold bits of
    /// those behind them.
    pub fn before(f: *const File, i: usize) usize {
        var k = i;
        var n: usize = 0;
        while (k > 0 and (n < 700 or i - k < 2)) {
            k -= 1;
            n += f.frame(k).len -| 36;
        }
        return k;
    }
};

const Bits = struct {
    b: []const u8,
    at: usize = 0,
    /// The next 32 bits; zeros behind the end.
    fn peek(s: *const Bits) u32 {
        const i = s.at >> 3;
        var x: u64 = 0;
        if (i + 5 <= s.b.len) {
            x = std.mem.readInt(u40, s.b[i..][0..5], .big);
        } else {
            for (0..5) |k| x = (x << 8) | @as(u64, if (i + k < s.b.len) s.b[i + k] else 0);
        }
        return @truncate(x >> @as(u6, @intCast(8 - (s.at & 7))));
    }
    fn get(s: *Bits, n: usize) u32 {
        if (n == 0) return 0;
        defer s.at += n;
        return s.peek() >> @as(u5, @intCast(32 - n));
    }
};

/// One granule of one channel.
const Part = struct {
    bits: u32 = 0,
    pairs: u32 = 0,
    gain: i32 = 0,
    compress: u32 = 0,
    kind: u2 = 0,
    mixed: bool = false,
    tables: [3]u5 = @splat(0),
    sub: [3]i32 = @splat(0),
    /// Lines where the first and the second region end.
    ends: [2]u32 = @splat(576),
    lift: bool = false,
    coarse: bool = false,
    quads: u1 = 0,
    keep: u4 = 0,

    // Widths of its bands: the long ones, then each short one three times.
    n_long: usize = 0,
    n: usize = 0,
    bands: [39]u8 = undefined,
};

pub const Decoder = struct {
    /// Bits that later frames refer to, then those of this frame.
    store: [2560]u8 = undefined,
    n_store: usize = 0,
    over: [2][576]f32 = undefined,
    v: [2][1024]f32 = undefined,
    at: usize = 0,
    cos36: [36][18]f32 = undefined,
    cos12: [12][6]f32 = undefined,
    cos64: [64][32]f32 = undefined,
    shapes: [4][36]f32 = undefined,

    pub fn init(d: *Decoder) void {
        const pi = std.math.pi;
        for (&d.cos36, 0..) |*r, i| for (r, 0..) |*x, k| {
            x.* = @floatCast(@cos(pi / 72.0 * f(2 * i + 19) * f(2 * k + 1)));
        };
        for (&d.cos12, 0..) |*r, i| for (r, 0..) |*x, k| {
            x.* = @floatCast(@cos(pi / 24.0 * f(2 * i + 7) * f(2 * k + 1)));
        };
        for (&d.cos64, 0..) |*r, i| for (r, 0..) |*x, k| {
            x.* = @floatCast(@cos(pi / 64.0 * f(i + 16) * f(2 * k + 1)));
        };
        for (0..36) |i| {
            const long: f32 = @floatCast(@sin(pi / 36.0 * (f(i) + 0.5)));
            const short: f32 = @floatCast(@sin(pi / 12.0 * (f(i % 6) + 0.5)));
            const fall: f32 = @floatCast(@sin(pi / 12.0 * (f(i % 6) + 6.5)));
            d.shapes[0][i] = long;
            d.shapes[1][i] = if (i < 18) long else if (i < 24) 1 else if (i < 30) fall else 0;
            d.shapes[2][i] = if (i < 6) short else if (i < 12) fall else 0;
            d.shapes[3][i] = if (i < 6) 0 else if (i < 12) short else if (i < 18) 1 else long;
        }
        d.reset();
    }
    fn f(x: usize) f64 {
        return @floatFromInt(x);
    }
    pub fn reset(d: *Decoder) void {
        d.n_store = 0;
        d.at = 0;
        for (&d.over) |*o| o.* = @splat(0);
        for (&d.v) |*o| o.* = @splat(0);
    }

    /// Decodes a frame; both channels are filled. How many samples.
    pub fn frame(d: *Decoder, b: []const u8, out: *[2][most]f32) usize {
        const h = head(b) orelse return 0;
        const samples = h.samples();
        for (out) |*o| @memset(o[0..samples], 0);
        const side = h.body() + h.sideBytes();
        if (b.len < side) return samples;
        var s = Bits{ .b = b[h.body()..side] };
        const rounds: usize = if (h.v1) 2 else 1;
        const back = s.get(if (h.v1) 9 else 8);
        _ = s.get(if (h.v1) (if (h.channels == 1) @as(usize, 5) else 3) else h.channels);
        var parts: [2][2]Part = @splat(@splat(.{}));
        if (h.v1) for (0..h.channels) |c| {
            parts[1][c].keep = @intCast(s.get(4));
        };
        var fine = true;
        for (parts[0..rounds]) |*l| for (l[0..h.channels]) |*p| {
            if (!read(&s, &h, p)) fine = false;
        };
        const main = b[side..];
        const had = d.n_store;
        @memcpy(d.store[had..][0..main.len], main);
        d.n_store += main.len;
        defer {
            const n = @min(d.n_store, 511);
            std.mem.copyForwards(u8, d.store[0..n], d.store[d.n_store - n .. d.n_store]);
            d.n_store = n;
        }
        if (!fine or back > had) return samples;
        var m = Bits{ .b = d.store[had - back .. d.n_store] };
        var scales: [2][39]u8 = @splat(@splat(0));
        for (parts[0..rounds], 0..) |*l, g| {
            var x: [2][576]f32 = @splat(@splat(0));
            var places: [39]u8 = @splat(0);
            for (0..h.channels) |c| {
                const p = &l[c];
                const end = m.at + p.bits;
                readScales(&m, &h, p, &scales[c], &places, c == 1);
                lines(&m, end, p, &x[c]);
                m.at = end;
                weigh(p, &scales[c], &x[c]);
            }
            if (h.channels == 2) join(&h, &l[1], &places, &x);
            for (0..h.channels) |c| {
                d.finish(&l[c], &x[c], c, out[c][g * 576 ..][0..576]);
            }
            d.at = (d.at -% 18 * 64) & 1023;
        }
        if (h.channels == 1) @memcpy(out[1][0..samples], out[0][0..samples]);
        return samples;
    }

    fn read(s: *Bits, h: *const Head, p: *Part) bool {
        p.bits = s.get(12);
        p.pairs = s.get(9);
        p.gain = @intCast(s.get(8));
        p.compress = s.get(if (h.v1) 4 else 9);
        const long = &long_bands[h.row];
        const short = &short_bands[h.row];
        if (s.get(1) == 1) {
            p.kind = @intCast(s.get(2));
            p.mixed = s.get(1) == 1;
            for (p.tables[0..2]) |*t| t.* = @intCast(s.get(5));
            for (&p.sub) |*x| x.* = @intCast(s.get(3));
            p.ends[0] = 0;
            if (p.kind == 2) {
                for (short[0..3]) |w| p.ends[0] += 3 * @as(u32, w);
            } else for (long[0..8]) |w| {
                p.ends[0] += w;
            }
        } else {
            for (&p.tables) |*t| t.* = @intCast(s.get(5));
            const a = s.get(4) + 1;
            const b = a + s.get(3) + 1;
            p.ends = .{ 0, 0 };
            for (long, 0..) |w, i| {
                if (i < a) p.ends[0] += w;
                if (i < b) p.ends[1] += w;
            }
        }
        p.lift = if (h.v1) s.get(1) == 1 else p.compress >= 500;
        p.coarse = s.get(1) == 1;
        p.quads = @intCast(s.get(1));
        if (p.kind == 2) {
            var from: usize = 0;
            if (p.mixed) {
                // The first 36 lines are long.
                var n: usize = 0;
                while (n < 36) : (p.n_long += 1) {
                    p.bands[p.n_long] = long[p.n_long];
                    n += long[p.n_long];
                }
                from = 3;
            }
            p.n = p.n_long;
            for (short[from..]) |w| for (0..3) |_| {
                p.bands[p.n] = w;
                p.n += 1;
            };
        } else {
            p.n_long = 22;
            p.n = 22;
            p.bands[0..22].* = long.*;
        }
        return p.pairs <= 288;
    }

    /// `places`: where bands lie between the speakers, for "intensity".
    fn readScales(m: *Bits, h: *const Head, p: *const Part, to: *[39]u8, places: *[39]u8, right: bool) void {
        if (h.v1) {
            const k = p.compress;
            const sizes = [2]usize{ ([16]u8{ 0, 0, 0, 0, 3, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4 })[k], ([16]u8{ 0, 1, 2, 3, 0, 1, 2, 3, 1, 2, 3, 1, 2, 3, 2, 3 })[k] };
            if (p.kind == 2) {
                const cut = p.n - 21;
                for (to, 0..) |*x, i| x.* = if (i < p.n - 3) @intCast(m.get(sizes[if (i < cut) 0 else 1])) else 0;
            } else {
                for ([_][2]u8{ .{ 0, 6 }, .{ 6, 11 }, .{ 11, 16 }, .{ 16, 21 } }, 0..) |g, i| {
                    if ((p.keep >> @as(u2, @intCast(3 - i))) & 1 == 1) continue;
                    for (to[g[0]..g[1]]) |*x| x.* = @intCast(m.get(sizes[i / 2]));
                }
                @memset(to[21..], 0);
            }
            if (right) for (places, to) |*x, y| {
                x.* = if (y == 7) 255 else y;
            };
            return;
        }
        var k = p.compress;
        var s: [4]u32 = @splat(0);
        var set: usize = 0;
        if (right and h.intensity) {
            k >>= 1;
            if (k < 180) {
                s = .{ k / 36, (k % 36) / 6, k % 6, 0 };
                set = 3;
            } else if (k < 244) {
                k -= 180;
                s = .{ k >> 4, (k >> 2) & 3, k & 3, 0 };
                set = 4;
            } else {
                k -= 244;
                s = .{ k / 3, k % 3, 0, 0 };
                set = 5;
            }
        } else if (k < 400) {
            s = .{ (k >> 4) / 5, (k >> 4) % 5, (k >> 2) & 3, k & 3 };
        } else if (k < 500) {
            k -= 400;
            s = .{ (k >> 2) / 5, (k >> 2) % 5, k & 3, 0 };
            set = 1;
        } else {
            k -= 500;
            s = .{ k / 3, k % 3, 0, 0 };
            set = 2;
        }
        const counts = low_bands[set][if (p.kind != 2) 0 else if (p.mixed) 2 else 1];
        to.* = @splat(0);
        var i: usize = 0;
        for (counts, s) |n, bits| for (0..n) |_| {
            const x = m.get(bits);
            to[i] = @intCast(x);
            if (right) places[i] = if (bits > 0 and x == (@as(u32, 1) << @as(u5, @intCast(bits))) - 1) 255 else @intCast(x);
            i += 1;
        };
    }

    fn lines(m: *Bits, end: usize, p: *const Part, x: *[576]f32) void {
        var i: usize = 0;
        while (i < p.pairs * 2) {
            const t = p.tables[if (i < p.ends[0]) 0 else if (i < p.ends[1]) 1 else 2];
            const k = books_of[t];
            if (k == none) {
                i += 2;
                continue;
            }
            if (m.at >= end) return;
            const c = pick(&books[k], m);
            for ([2]u8{ c >> 4, c & 15 }) |y0| {
                var y: u32 = y0;
                if (y == 15) y += m.get(more[t]);
                if (y > 0) {
                    const w = if (y < 16) small[y] else large(y);
                    x[i] = if (m.get(1) == 1) -w else w;
                }
                i += 1;
            }
        }
        // Fours of 0 and 1 until the bits end
        while (i + 4 <= 576 and m.at < end) {
            const c = if (p.quads == 1) @as(u8, @intCast(15 - m.get(4))) else pick(&books[books.len - 1], m);
            var four: [4]f32 = @splat(0);
            for (&four, 0..) |*y, k| if ((c >> @as(u3, @intCast(3 - k))) & 1 == 1) {
                y.* = if (m.get(1) == 1) -1 else 1;
            };
            if (m.at > end) return;
            x[i..][0..4].* = four;
            i += 4;
        }
    }
    fn large(y: u32) f32 {
        const w: f32 = @floatFromInt(y);
        return w * std.math.cbrt(w);
    }
    fn weigh(p: *const Part, scales: *const [39]u8, x: *[576]f32) void {
        var at: usize = 0;
        for (p.bands[0..p.n], 0..) |w, i| {
            var s: i32 = scales[i];
            var e = p.gain - 210;
            if (i >= p.n_long) e -= 8 * p.sub[(i - p.n_long) % 3] else if (p.lift and p.kind != 2) s += lifts[i];
            e -= s * (if (p.coarse) @as(i32, 4) else 2);
            const k = @exp2(@as(f32, @floatFromInt(e)) / 4);
            const end = @min(576, at + w);
            for (x[at..end]) |*y| y.* *= k;
            at = end;
        }
    }
    /// Two channels that were written together.
    fn join(h: *const Head, p: *const Part, places: *const [39]u8, x: *[2][576]f32) void {
        const half = std.math.sqrt1_2;
        const middle = struct {
            fn go(l: []f32, r: []f32) void {
                for (l, r) |*a, *b| {
                    const s = a.* + b.*;
                    b.* = (a.* - b.*) * half;
                    a.* = s * half;
                }
            }
        }.go;
        if (!h.intensity) {
            if (h.ms) middle(&x[0], &x[1]);
            return;
        }
        // Above the last band where the right one has something of its own
        var top: [3]usize = @splat(0);
        var at: usize = 0;
        for (p.bands[0..p.n], 0..) |w, i| {
            const end = @min(576, at + w);
            for (x[1][at..end]) |y| if (y != 0) {
                top[if (p.kind == 2) (i -% p.n_long) % 3 else 0] = i + 1;
                break;
            };
            at = end;
        }
        if (p.kind != 2 or p.n_long > 0) top = @splat(@max(top[0], top[1], top[2]));
        const step: usize = if (p.kind == 2) 3 else 1;
        at = 0;
        for (p.bands[0..p.n], 0..) |w, i| {
            const end = @min(576, at + w);
            defer at = end;
            const l = x[0][at..end];
            const r = x[1][at..end];
            const from = top[if (p.kind == 2) (i -% p.n_long) % 3 else 0];
            var place = places[i];
            // The last band has none of its own.
            if (i + step >= p.n) place = if (i >= step and i - step >= from) places[i - step] else if (h.v1) 3 else 0;
            if (i < from or place == 255) {
                if (h.ms) middle(l, r);
                continue;
            }
            var k: [2]f32 = .{ 1, 1 };
            if (h.v1) {
                const q = @tan(@as(f32, @floatFromInt(@min(place, 5))) * std.math.pi / 12.0);
                k = if (place >= 6) .{ 1, 0 } else .{ q / (1 + q), 1 / (1 + q) };
            } else if (place > 0) {
                const q = @exp2(-@as(f32, @floatFromInt((place + 1) / 2)) * (if (p.compress & 1 == 1) @as(f32, 0.5) else 0.25));
                if (place & 1 == 1) k[0] = q else k[1] = q;
            }
            for (l, r) |*a, *b| {
                b.* = a.* * k[1];
                a.* *= k[0];
            }
        }
    }

    fn finish(d: *Decoder, p: *const Part, x: *[576]f32, c: usize, out: *[576]f32) void {
        if (p.kind == 2) {
            // The three windows of a band stand one after the other; now line by line.
            var at: usize = 0;
            for (p.bands[0..p.n_long]) |w| at += w;
            var i = p.n_long;
            while (i < p.n) : (i += 3) {
                const w: usize = p.bands[i];
                if (at + 3 * w > 576) break;
                var row: [576]f32 = undefined;
                for (0..w) |k| for (0..3) |j| {
                    row[k * 3 + j] = x[at + j * w + k];
                };
                @memcpy(x[at..][0 .. 3 * w], row[0 .. 3 * w]);
                at += 3 * w;
            }
        }
        const seams: usize = if (p.kind != 2) 31 else if (p.mixed) 1 else 0;
        for (1..seams + 1) |b| for (folds, 0..) |k, i| {
            const cs = 1 / @sqrt(1 + k * k);
            const up = x[18 * b - 1 - i];
            const dn = x[18 * b + i];
            x[18 * b - 1 - i] = (up - dn * k) * cs;
            x[18 * b + i] = (dn + up * k) * cs;
        };
        // Lines to time, band by band
        var t: [18][32]f32 = undefined;
        for (0..32) |b| {
            const in: @Vector(18, f32) = x[18 * b ..][0..18].*;
            var y: [36]f32 = @splat(0);
            const kind = if (p.mixed and b < 2) 0 else p.kind;
            if (kind == 2) {
                for (0..3) |w| {
                    var l: [6]f32 = undefined;
                    for (&l, 0..) |*q, k| q.* = x[18 * b + 3 * k + w];
                    for (0..12) |i| y[6 + 6 * w + i] += @reduce(.Add, @as(@Vector(6, f32), l) * @as(@Vector(6, f32), d.cos12[i])) * d.shapes[2][i];
                }
            } else {
                for (&y, 0..) |*q, i| q.* = @reduce(.Add, in * @as(@Vector(18, f32), d.cos36[i])) * d.shapes[kind][i];
            }
            const o = d.over[c][18 * b ..][0..18];
            for (0..18) |i| {
                const s = y[i] + o[i];
                t[i][b] = if (i & b & 1 == 1) -s else s;
                o[i] = y[18 + i];
            }
        }
        // Bands to samples
        const v = &d.v[c];
        var at = d.at;
        for (&t, 0..) |*s, n| {
            at = (at -% 64) & 1023;
            for (0..64) |i| v[at + i] = @reduce(.Add, @as(@Vector(32, f32), s.*) * @as(@Vector(32, f32), d.cos64[i]));
            var sum: @Vector(32, f32) = @splat(0);
            for (0..8) |i| {
                const a: @Vector(32, f32) = v[(at + 128 * i) & 1023 ..][0..32].*;
                const b: @Vector(32, f32) = v[(at + 128 * i + 96) & 1023 ..][0..32].*;
                sum += a * @as(@Vector(32, f32), window[2 * i]) + b * @as(@Vector(32, f32), window[2 * i + 1]);
            }
            out[32 * n ..][0..32].* = sum;
        }
    }
};

// ── Tables of the standard, for the encoder too (src/audio/mp3_write.sig) ──────────────────────────────────────────────

pub const folds = [8]f32{ -0.6, -0.535, -0.33, -0.185, -0.095, -0.041, -0.0142, -0.0037 };
const lifts = [22]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 3, 2, 0 };
const small = [16]f32{ 0, 1, 2.519842, 4.326749, 6.349604, 8.549880, 10.902724, 13.390518, 16, 18.720754, 21.544347, 24.463781, 27.473142, 30.567351, 33.741992, 36.993181 };
/// Of 11025 and 12000, 8000, 22050, 24000, 16000, 44100, 48000, 32000 Hz.
pub const long_bands = [8][22]u8{
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 12, 12, 12, 12, 12, 12, 16, 20, 24, 28, 32, 40, 48, 56, 64, 76, 90, 2, 2, 2, 2, 2 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 18, 22, 26, 32, 38, 46, 54, 62, 70, 76, 36 },
    .{ 6, 6, 6, 6, 6, 6, 8, 10, 12, 14, 16, 20, 24, 28, 32, 38, 46, 52, 60, 68, 58, 54 },
    .{ 4, 4, 4, 4, 4, 4, 6, 6, 8, 8, 10, 12, 16, 20, 24, 28, 34, 42, 50, 54, 76, 158 },
    .{ 4, 4, 4, 4, 4, 4, 6, 6, 6, 8, 10, 12, 16, 18, 22, 28, 34, 40, 46, 54, 54, 192 },
    .{ 4, 4, 4, 4, 4, 4, 6, 6, 8, 10, 12, 16, 20, 24, 30, 38, 46, 56, 68, 84, 102, 26 },
};
pub const short_bands = [8][13]u8{
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 30, 40, 18 },
    .{ 8, 8, 8, 12, 16, 20, 24, 28, 36, 2, 2, 2, 26 },
    .{ 4, 4, 4, 6, 6, 8, 10, 14, 18, 26, 32, 42, 18 },
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 32, 44, 12 },
    .{ 4, 4, 4, 6, 8, 10, 12, 14, 18, 24, 30, 40, 18 },
    .{ 4, 4, 4, 4, 6, 8, 10, 12, 14, 18, 22, 30, 56 },
    .{ 4, 4, 4, 4, 6, 6, 10, 12, 14, 16, 20, 26, 66 },
    .{ 4, 4, 4, 4, 6, 8, 12, 16, 20, 26, 34, 42, 12 },
};
/// How many bands have scale factors of each size at the low rates: of long
/// blocks, short ones, mixed ones.
const low_bands = [6][3][4]u8{
    .{ .{ 6, 5, 5, 5 }, .{ 9, 9, 9, 9 }, .{ 6, 9, 9, 9 } },
    .{ .{ 6, 5, 7, 3 }, .{ 9, 9, 12, 6 }, .{ 6, 9, 12, 6 } },
    .{ .{ 11, 10, 0, 0 }, .{ 18, 18, 0, 0 }, .{ 15, 18, 0, 0 } },
    .{ .{ 7, 7, 7, 0 }, .{ 12, 12, 12, 0 }, .{ 6, 15, 12, 0 } },
    .{ .{ 6, 6, 6, 3 }, .{ 12, 9, 9, 6 }, .{ 6, 12, 9, 6 } },
    .{ .{ 8, 8, 5, 0 }, .{ 15, 12, 9, 0 }, .{ 6, 18, 9, 0 } },
};
const none = 255;
/// Which of `books` a table number means, and bits that follow a 15.
pub const books_of = [32]u8{ none, 0, 1, 2, none, 3, 4, 5, 6, 7, 8, 9, 10, 11, none, 12, 13, 13, 13, 13, 13, 13, 13, 13, 14, 14, 14, 14, 14, 14, 14, 14 };
pub const more = [32]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 6, 8, 10, 13, 4, 5, 6, 7, 8, 9, 11, 13 };

const Book = struct {
    n: usize,
    /// Codes with their first bit at bit 18, in their order.
    code: [256]u32,
    size: [256]u8,
    pair: [256]u8,
    /// Where to look for the first 8 bits.
    look: [256]u8,
};
fn pick(b: *const Book, m: *Bits) u8 {
    const x = m.peek() >> 13;
    var i: usize = b.look[x >> 11];
    while (i + 1 < b.n and b.code[i + 1] <= x) i += 1;
    m.at += b.size[i];
    return b.pair[i];
}
const books = blk: {
    @setEvalBranchQuota(1_000_000);
    var l: [codes.len]Book = undefined;
    for (codes, &l) |s, *b| {
        b.* = .{ .n = 0, .code = @splat(0), .size = @splat(0), .pair = @splat(0), .look = @splat(0) };
        var at: u32 = 0;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '\n') {
                i += 1;
                continue;
            }
            const size = s[i + 2] - '`';
            b.code[b.n] = at;
            b.pair[b.n] = (digit(s[i]) << 4) | digit(s[i + 1]);
            b.size[b.n] = size;
            at += 1 << (19 - size);
            b.n += 1;
            i += 3;
        }
        var k: usize = 0;
        for (&b.look, 0..) |*x, j| {
            while (k + 1 < b.n and b.code[k + 1] <= j << 11) k += 1;
            x.* = @intCast(k);
        }
    }
    break :blk l;
};
fn digit(c: u8) u8 {
    return if (c <= '9') c - '0' else c - 'a' + 10;
}
/// The codes of pairs in rising order: x and y, and a letter for how many
/// bits (a: 1). Tables 1, 2, 3, 5 to 13, 15, 16, 24, and the first of the fours.
pub const codes = [_][]const u8{
    \\11c01c10b00a
    ,
    \\22f02f12e21e20e11c01c10c00a
    ,
    \\22f02f12e21e20e10c11b01b00b
    ,
    \\33h23h32g31f13g03g30g22g12f21f02f20f11c01c10c00a
    ,
    \\33g03g23f32f30f13e31e22e02e12d21d20d01c11b10c00c
    ,
    \\55j45j54j53j35i44i25i52i15h51h05i34i50h43i33i24h42h14g41g40g04h23h32h03h13g31g30g22g12f21e02f20f11d01c10c00a
    ,
    \\55k54k45j53i35j44j25i52i05i15h51h34i43i50i33i24h42h14h41g04h40h23h32h13h31h03h30h22f02f20f12d21d11b01c10c00b
    ,
    \\55i45i35h53h54i05i44h25h52h15h51g34g43g50h04h24g42g33g40g14f41f23f32f13e31e03f30f22e02e12d21d20d11c01c10c00c
    ,
    \\77k67k76k57k75k66k47j74j56j65j37j73j46j55k54k63j27i72i64j07j70i62i45j35j06i53j44j17h71h36i26i25j52j15i51i34j43j16h61h60h05i50i24i42i33i04i14h41h40h23h
    \\32h03h13g31g30g22g12f21f02f20f11d01c10c00a
    ,
    \\77j67j76j75j66j47j74j57k55k56j65j37i73i46i45j54j35j53j27h72h64i07i71g17h70h36h63h60h44i25i52i05i15h62g26h06h16g61g51h34h50h43i33i24h42h14h41h04h40h23g
    \\32g13f31f03g30g22f21e12d02e20e11c01c10c00b
    ,
    \\77j67j76i57i75i66i47i74i65i56h37h73i55i27h72h46h64h17h71h07i70i36h63h45h54h44h06i05i26g62g61g16h60h35h53h25h52h15g51g34g43g50h04h24g42g14g33f41f23f32f
    \\40g03g30f13e31e22e12d21d02e20e00d11c01c10c
    ,
    \\fesfcsfdredqffpefpdfpeepcfpdepbfpfbpcepdcpafqe9qecoddofapcdpbeoebo9fof9oeaobdodbo8fof8occoaep9ep8eo7fp7epf7ndanadobcocbof6o6fne8n5fn9dnd9nf5ne7nacnbbn
    \\4fnf4ncaoe6of3n3fm8dnd8n2fmf2m6en9cn0fmc9n5enabm7dnd7n4emc8nd6n3emb9m9bnaan1flf1lf0lbame5me4m8cm6dme3me2l2em0em1ele1le0m5dmd5m7cmc7m4dm8bmb8md4m9ama9m
    \\6cmc6l3dld3m7bm2dld2l1dlb7l5cmc5m99m7amc3la7m97m4bld1k0dld0l8ala8l4clc4l6blb6l3ck2ckc2k5bkb5l89l1ckc1k98l0clc0kb4l6ala6l79l3bkb3k88l5al2bka5l69la4k78l
    \\87l94k77l76lb2j1bjb1j0bkb0k96k4ak3aka3k59k95k2aja2j1aja1j0ak68ka0j86k49k93j39k58k85k67k29j92j57k75k38j83j66k47k74k56k65k73k19i91i09j90j48j84j72j46k64k
    \\28i82i18i37j27j17i71i55j07j70j36j63j45j54j26j62j35j81h08i80i16i61i06i60i53j44j25i52i05i15h51h34i43i50i24i42i33i14h41g04h40h23h32h13g31g03g30g22g12f21f
    \\02f20f11d01d10c00a
    ,
    \\ffmefmfemdfmeelfdmcfmfcmdemedmbfmfblcemecmddlaflfalbeleblcdldcl9flf9lealbdldbl8flf8lccl9ele9l7flf7ladldalbcl6flaem0fmcbkf6k8ele8l5fl9dlf5k7eke7kackcak
    \\bbkd9l8dl4fkf4k3fkf3kd8ke6k2fkf2k6elf0l1fkf1k9ckc9k5ekabkbake5k7dkd7k4eke4k8ckc8k3ek6dkd6ke3k9bkb9k2ekaake2k1eke1k0ele0l5dkd5k7ckc7k4dk8bkd4jb8k9aka9k
    \\6ckc6k3dkd3jd2j2dk0dk1dj7bjb7jd1j5ckd0kc5j8aja8j4cjc4j6bjb6j99k0ck3cjc3j7aja7ja6jc0k0bkc2i2cj5bjb5j1cj89j98jc1j4bjb4j6aj3bj79jb3i97j88j2bj5ajb2ia5j1bj
    \\b1ib0j69j96j4aja4j78j87j3aja3i59i95i2aia2i1aia1i0aja0j68i86i49i94i39i93i77j09j58i85i29i67i76i92i91h19i90i48i84i57i75i38i83i66i47i28h82h18h81h74i08i80i
    \\56i65i37i73i46i27h72h64h17h55h71h07i70i36h63h45h54h26h62h16h06i60i35h61g53h44h25g52g15g51g05h50h34g43g24g42g33g41f14g04g23f32f40g03g13f31f30f22e12e21e
    \\02e20e11c01d10d00c
    ,
    \\efkfekdfkfdkcfkfckbfkfbkafjfak9fkf9kf8k8fj7fjf7j6fjf6jffh5fjf5j4fif4if3if0i3fjcepecqddqdeoe9oeapd9peenedoebobencdndcodboaenccnadodao7eoacocanc9o7do5en
    \\bdmf2h2fi0fi1fhf1h9embcncbn8ene8n9dne7nbbn8dnd8n6ene6m9cmabnbane5nd7n4eme4n8cnc8m3em6dmd6n9bnb9naane1md4mb8na9n7bmb7nd0ne3l0eme0m5dmd5m7cmc7m4dm8bm9am
    \\6cmc6m3dm5cmc5m0dl8ama8m99m4cmb6m7am3cl5bm89m1clc0l98m79me2k2el1eld3l2dld2ld1l3bl97m88m1dkc4l6blc3la7l2ckc2lb5lc1l0cl4blb4l6ala6lb3k5ala5l2bkb2k1bkb1k
    \\0blb0l69l96l4ala4l78l87la3k3al59l2ak95l68la1k86l77l94k49l57l67ka2j1aj0aka0k39k93k58k85k29j92j76k09k19j91j90k48k84k75k38k83k66k28k82j47k74k18j81j80j08k
    \\56k37j73j65k46k27j72j64k55k07j17i71i70j36j63j45j54j26j62i16i61i06j60j53i35j44j25i52i51h15i05i34i43i50i24i42i33i14h41h04i40i23h32h13g31g03h30h22g12f21f
    \\02f20f11d01d10c00a
    ,
    \\efhfehdfhfdhcfhfchbfhfbhfagafh9fhf9gf8g8fh7fhf7g6fgf6g5fgf5g4fgf4g3fgf3g2fgf2gf1g1fhf0h0fieekdekedkcekeckddkbekebkcdkdckaekeakbdkdbkcck9eke9kadkdakbck
    \\cbk8eke8k9dkd9k7eke7kackffdcakbbk8dkd8k0ele0l0dke6j6ek9ckc9j5ejbaje5jabk7dkd7je4j8cjc8j4ek2ek3ej6djd6je3j9bjb9jaaje2j1eje1j5djd5j7cjc7j4dj8bjb8jd4j9aj
    \\a9j6cjc6j3djd3j2djd2j1dj7bjb7jd1j5cjc5j8aja8j99j4cjc4j6bjb6jd0k0ck3cjc3j7aja7j2cjc2j5bjb5j1cj89j98jc1j4bjc0k0bk3bjb0k0ak1ajb4i6aja6j79j97ja0k09k90jb3i
    \\88i2bj5ajb2ia5j1bjb1j69j96ia4i4aj78j87i3aia3i59i95i2aia2ia1i68i86i77i49i94i39i93i58i85i29i67i76i92i19i91i48i84i57i75i38i83i66i28i82i18i47i74i81i08j80j
    \\56i65i17i07j70j73h37i27i72h46h64h55h71h36h63h45h54h26h62h16h61h06i60i35h53h44h25h52h15h05i50i51g34h43h24g42g33g14g41g04h40h23g32g13f31f03g30g22f12e21e
    \\02f20f11d01d10d00d
    ,
    "0bf0ff0df0ef07f05f09e06e03e0ae0ce02d01d04d08d00a",
};
/// Half of the window of the bands, times 65536, all humps as they are.
pub const hump = [257]i32{
    0, -1, -1, -1, -1, -1, -1, -2, -2, -2, -2, -3, -3, -4, -4, -5, -5, -6, -7, -7,
    -8, -9, -10, -11, -13, -14, -16, -17, -19, -21, -24, -26, -29, -31, -35, -38, -41, -45, -49, -53,
    -58, -63, -68, -73, -79, -85, -91, -97, -104, -111, -117, -125, -132, -139, -147, -154, -161, -169, -176, -183,
    -190, -196, -202, -208, -213, -218, -222, -225, -227, -228, -228, -227, -224, -221, -215, -208, -200, -189, -177, -163,
    -146, -127, -106, -83, -57, -29, 2, 36, 72, 111, 153, 197, 244, 294, 347, 401, 459, 519, 581, 645,
    711, 779, 848, 919, 991, 1064, 1137, 1210, 1283, 1356, 1428, 1498, 1567, 1634, 1698, 1759, 1817, 1870, 1919, 1962,
    2001, 2032, 2057, 2075, 2085, 2087, 2080, 2063, 2037, 2000, 1952, 1893, 1822, 1739, 1644, 1535, 1414, 1280, 1131, 970,
    794, 605, 402, 185, -45, -288, -545, -814, -1095, -1388, -1692, -2006, -2330, -2663, -3004, -3351, -3705, -4063, -4425, -4788,
    -5153, -5517, -5879, -6237, -6589, -6935, -7271, -7597, -7910, -8209, -8491, -8755, -8998, -9219, -9416, -9585, -9727, -9838, -9916, -9959,
    -9966, -9935, -9863, -9750, -9592, -9389, -9139, -8840, -8492, -8092, -7640, -7134, -6574, -5959, -5288, -4561, -3776, -2935, -2037, -1082,
    -70, 998, 2122, 3300, 4533, 5818, 7154, 8540, 9975, 11455, 12980, 14548, 16155, 17799, 19478, 21189, 22929, 24694, 26482, 28289,
    30112, 31947, 33791, 35640, 37489, 39336, 41176, 43006, 44821, 46617, 48390, 50137, 51853, 53534, 55178, 56778, 58333, 59838, 61289, 62684,
    64019, 65290, 66494, 67629, 68692, 69679, 70590, 71420, 72169, 72835, 73415, 73908, 74313, 74630, 74856, 74992, 75038,
};
const window = blk: {
    @setEvalBranchQuota(10_000);
    var w: [16][32]f32 = undefined;
    for (&w, 0..) |*r, i| for (r, 0..) |*x, j| {
        const k = 32 * i + j;
        const h: f32 = @floatFromInt(hump[if (k > 256) 512 - k else k]);
        x.* = h / 65536 * (if ((i / 2) % 2 == 1) -1 else 1);
    };
    break :blk w;
};

fn far(b: []const u8, comptime want: fn (c: usize, t: f64) f64, rate: f64, n: usize) !f64 {
    const T = struct {
        var d: Decoder = .{};
        var out: [2][most]f32 = undefined;
        var room: [1000]u32 = undefined;
    };
    const file = File.open(b, &T.room) orelse return error.NotMp3;
    try std.testing.expectEqual(@as(u64, n), file.samples);
    T.d.init();
    var err: f64 = 0;
    var all: f64 = 0;
    var at: usize = 0;
    for (0..file.at.len) |i| {
        const k = T.d.frame(file.frame(i), &T.out);
        for (0..k) |j| {
            const s = @as(i64, @intCast(at + j)) - file.skip;
            if (s < 0 or s >= n) continue;
            for (0..file.head.channels) |c| {
                const w = want(c, @as(f64, @floatFromInt(s)) / rate);
                err += (T.out[c][j] - w) * (T.out[c][j] - w);
                all += w * w;
            }
        }
        at += k;
    }
    // As decibels
    return 10 * @log10(all / err);
}
test "tones come back as they were" {
    const S = struct {
        fn both(c: usize, t: f64) f64 {
            const w = 2 * std.math.pi * t;
            if (c == 0) return 0.5 * @sin(440 * w);
            return 0.25 * @sin(660 * w) + 0.5 * @sin(3000 * w) * @exp(-200 * @mod(t, 0.1));
        }
        fn one(_: usize, t: f64) f64 {
            return 0.5 * @sin(2 * std.math.pi * 440 * t);
        }
    };
    const a = try far(@embedFile("tone.mp3"), S.both, 44100, 22050);
    const b = try far(@embedFile("low.mp3"), S.one, 22050, 8820);
    if (a < 15 or b < 15) {
        std.debug.print("only {d:.1} and {d:.1} dB\n", .{ a, b });
        return error.SoundsWrong;
    }
}
test "whatever is in a file, it ends" {
    const T = struct {
        var d: Decoder = .{};
        var b: [9194]u8 = undefined;
        var out: [2][most]f32 = undefined;
        var room: [1000]u32 = undefined;
    };
    T.d.init();
    var r = std.Random.DefaultPrng.init(5);
    for (0..60) |k| {
        @memcpy(&T.b, @embedFile("tone.mp3"));
        for (0..k * 3) |_| T.b[r.random().uintLessThan(usize, T.b.len)] = r.random().int(u8);
        const file = File.open(T.b[0 .. T.b.len - k * 7], &T.room) orelse continue;
        for (0..file.at.len) |i| _ = T.d.frame(file.frame(i), &T.out);
    }
    for ([_][]const u8{ "", "ID3", "ID3\x04\x00\x00\x7f\x7f\x7f\x7f", "\xff\xfb\x90\x00" }) |b| try std.testing.expect(File.open(b, &T.room) == null);
}
