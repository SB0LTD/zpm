//! Samples to MPEG audio layer III ("MP3"), written after the standard
//! (ISO 11172-3 and 13818-3) with the tables of our own reader
//! (src/web/mp3.sig); no other encoder was looked at. A constant bit rate,
//! one channel or two, which are written as middle and difference where that
//! needs less. No allocator.
//!
//! What it does: the filter bank and the transform of the standard, short
//! windows where something begins suddenly, a simple picture of what the ear
//! does not hear beside what is loud, and the standard's two loops, which look
//! for the step of each band. Bits that an easy frame leaves go to a hard one.
//! Not here: the mixed windows, "intensity", a bit rate that changes.
//!
//! `frame` for each `Encoder.samples()` of the sound, the last one filled up
//! with zeros, then `end`, and `head` written over the first bytes of the file.
//! A decoder's sound comes `delay` samples later than the encoder's; `head`
//! says so, and our own reader leaves them out.
const std = @import("std");
const mp3 = @import("mp3_read");

/// Of a channel in a frame, at most.
pub const most = 1152;
/// What `frame` and `end` write at most.
pub const max_out = 16 << 10;
/// Samples before the sound, those of every decoder (529) not counted in.
pub const delay = 528 + 576;

const speeds = [2][15]u16{
    .{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
    .{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
};
pub fn takes(rate: u32) bool {
    return switch (rate) {
        8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000 => true,
        else => false,
    };
}
/// The largest bit rate, in thousands, that there is up to `wanted`; at least 32.
pub fn kbpsFor(rate: u32, wanted: u32) u32 {
    var best: u32 = 32;
    for (speeds[@intFromBool(rate >= 32000)][1..]) |k| if (k <= wanted and k > best) {
        best = k;
    };
    return best;
}

/// Lines and what is said of them.
const Part = struct {
    x: [576]f32 = undefined,
    /// 0 long, 1 before a short one, 2 short, 3 after one.
    kind: u2 = 0,
    /// The noise that each band may have, as the sum of its squares.
    allow: [39]f32 = undefined,
    /// About how many bits it wants.
    need: f32 = 0,
};
/// How the numbers of a part are written.
const Layout = struct {
    bits: u32 = 0,
    /// Lines in pairs, and where the fours behind them end.
    big: usize = 0,
    end: usize = 0,
    tables: [3]u5 = @splat(0),
    /// Bands in the first two regions, less one.
    a: u4 = 0,
    b: u3 = 0,
    quads: u1 = 0,
};
const Coded = struct {
    q: [576]u16 = @splat(0),
    gain: u8 = 210,
    scales: [39]u8 = @splat(0),
    coarse: bool = false,
    compress: u32 = 0,
    /// Of the scales.
    part2: u32 = 0,
    layout: Layout = .{},
};
/// The beginning of a frame that waits until its bytes behind it are known:
/// they are filled with the sound of this frame and of later ones.
const Waiting = struct { b: [36]u8 = undefined, n: usize = 0, hole: usize = 0 };

/// About 200 KB: keep it static.
pub const Encoder = struct {
    rate: u32,
    channels: usize,
    kbps: u32,
    v1: bool,
    /// Of the reader's tables of bands.
    row: usize,
    /// Lines from here on are left out: the bits do not reach that far.
    limit: usize,

    // Tables
    proto: [512]f32,
    turn: [32][64]f32,
    cos36: [18][36]f32,
    cos12: [6][12]f32,
    shapes: [4][36]f32,
    pow43: [8208]f32,
    /// Between two bands of long windows: how much of one covers the other.
    cover: [22][22]f32,
    /// What nobody hears, for a line of each band.
    faint_long: [22]f32,
    faint_short: [13]f32,

    past: [2][480 + 576]f32,
    /// The 32 bands of three granules in turn, 18 samples each.
    sub: [2][3][32][18]f32,
    at: usize,
    loud: [2][9]f32,
    /// Whether something begins in the granule that is written next, and in the one after it.
    now_short: bool,
    next_short: bool,
    last_kind: u2,

    /// Bits that earlier frames left, a whole number of bytes.
    saved: u32,
    most_saved: u32,
    usual: f32,
    /// What is left of the bytes that do not fit into whole frames.
    carry: u32,
    frames: u32,
    bytes: u64,
    fed: u64,

    main: [6 << 10]u8,
    main_n: usize,
    waits: [64]Waiting,
    waits_n: usize,

    parts: [2][2]Part,
    pair: [2][2]Part,
    best: Coded,
    trial: Coded,

    /// Null: no MP3 has this rate or this number of channels.
    pub fn init(e: *Encoder, rate: u32, channels: usize, kbps: u32) bool {
        if (!takes(rate) or channels < 1 or channels > 2) return false;
        e.rate = rate;
        e.channels = channels;
        e.kbps = kbpsFor(rate, kbps);
        e.v1 = rate >= 32000;
        e.row = mp3.head(&e.top(0, false)).?.row;
        const each = e.kbps / @as(u32, @intCast(channels));
        const highest: u32 = if (each >= 128) 20_000 else if (each >= 96) 18_500 else if (each >= 64) 16_500 else if (each >= 48) 14_500 else if (each >= 40) 12_500 else if (each >= 32) 11_000 else 8000;
        e.limit = @min(576, @as(usize, highest) * 1152 / rate);
        const pi = std.math.pi;
        for (&e.proto, 0..) |*x, i| {
            const h: f64 = @floatFromInt(mp3.hump[if (i > 256) 512 - i else i]);
            x.* = @floatCast(h / 65536 / 32 * (if ((i / 64) % 2 == 1) @as(f64, -1) else 1));
        }
        for (&e.turn, 0..) |*r, k| for (r, 0..) |*x, i| {
            x.* = @floatCast(@cos(pi / 64.0 * (f(i) - 16) * f(2 * k + 1)));
        };
        for (&e.cos36, 0..) |*r, k| for (r, 0..) |*x, i| {
            x.* = @floatCast(@cos(pi / 72.0 * f(2 * i + 19) * f(2 * k + 1)) / 9);
        };
        for (&e.cos12, 0..) |*r, k| for (r, 0..) |*x, i| {
            x.* = @floatCast(@cos(pi / 24.0 * f(2 * i + 7) * f(2 * k + 1)) / 3);
        };
        for (0..36) |i| {
            const long: f32 = @floatCast(@sin(pi / 36.0 * (f(i) + 0.5)));
            const short: f32 = @floatCast(@sin(pi / 12.0 * (f(i % 6) + 0.5)));
            const fall: f32 = @floatCast(@sin(pi / 12.0 * (f(i % 6) + 6.5)));
            e.shapes[0][i] = long;
            e.shapes[1][i] = if (i < 18) long else if (i < 24) 1 else if (i < 30) fall else 0;
            e.shapes[2][i] = if (i < 6) short else if (i < 12) fall else 0;
            e.shapes[3][i] = if (i < 6) 0 else if (i < 12) short else if (i < 18) 1 else long;
        }
        for (&e.pow43, 0..) |*x, i| x.* = @floatCast(std.math.pow(f64, f(i), 4.0 / 3.0));
        var barks: [22]f64 = undefined;
        var from: usize = 0;
        for (mp3.long_bands[e.row], &barks, &e.faint_long) |w, *z, *x| {
            const hz = (f(from) + f(w) / 2) * f(rate) / 1152;
            z.* = 13 * std.math.atan(0.00076 * hz) + 3.5 * std.math.atan((hz / 7500) * (hz / 7500));
            x.* = faint(f(from) * f(rate) / 1152, f(from + w) * f(rate) / 1152);
            from += w;
        }
        from = 0;
        for (mp3.short_bands[e.row], &e.faint_short) |w, *x| {
            x.* = faint(f(from) * f(rate) / 384, f(from + w) * f(rate) / 384);
            from += w;
        }
        for (&e.cover, 0..) |*r, to| for (r, 0..) |*x, of| {
            const z = barks[to] - barks[of];
            x.* = @floatCast(std.math.pow(f64, 10, -(if (z >= 0) 12 * z else -25 * z) / 10));
        };
        e.past = @splat(@splat(0));
        e.sub = @splat(@splat(@splat(@splat(0))));
        e.at = 0;
        e.loud = @splat(@splat(0));
        e.now_short = false;
        e.next_short = false;
        e.last_kind = 0;
        e.saved = 0;
        const longest = 144 * e.kbps * 1000 / (if (e.v1) rate else 2 * rate);
        e.most_saved = 8 * @as(u32, @min(if (e.v1) @as(u32, 511) else 255, 1440 -| longest));
        e.usual = 0;
        e.carry = 0;
        e.frames = 0;
        e.bytes = 0;
        e.fed = 0;
        e.main_n = 0;
        e.waits_n = 0;
        return true;
    }
    fn f(x: usize) f64 {
        return @floatFromInt(x);
    }
    /// The quietest line that is heard from `lo` to `hi` Hz, as a square; a
    /// full tone counts as 100 dB.
    fn faint(lo: f64, hi: f64) f32 {
        var least: f64 = 1e9;
        for (0..5) |i| {
            const k = @max(0.05, (lo + (hi - lo) * f(i) / 4) / 1000);
            const d = 3.64 * std.math.pow(f64, k, -0.8) - 6.5 * @exp(-0.6 * (k - 3.3) * (k - 3.3)) + 0.001 * k * k * k * k;
            least = @min(least, d);
        }
        return @floatCast(std.math.pow(f64, 10, (@min(least, 90) - 100) / 10));
    }

    /// Of a channel in one frame.
    pub fn samples(e: *const Encoder) usize {
        return if (e.v1) 1152 else 576;
    }
    fn sideBytes(e: *const Encoder) usize {
        return if (e.v1) (if (e.channels == 1) 17 else 32) else if (e.channels == 1) 9 else 17;
    }
    /// The four bytes before a frame.
    fn top(e: *const Encoder, pad: u1, middle: bool) [4]u8 {
        const version: u8 = if (e.rate >= 32000) 3 else if (e.rate >= 16000) 2 else 0;
        const r: u8 = if (e.rate % 11025 == 0) 0 else if (e.rate % 12000 == 0) 1 else 2;
        const all = &speeds[@intFromBool(e.rate >= 32000)];
        const speed: u8 = @intCast(std.mem.findScalar(u16, all, @intCast(e.kbps)).?);
        const mode: u8 = if (e.channels == 1) 3 else 1;
        return .{ 0xFF, 0xE0 | (version << 3) | (1 << 1) | 1, (speed << 4) | (r << 2) | (@as(u8, pad) << 1), (mode << 6) | (@as(u8, @intFromBool(middle)) << 5) | 4 };
    }

    /// The next frame's sound: `samples()` of each channel, in turn. The bytes
    /// of the file that are known by now, often none.
    pub fn frame(e: *Encoder, pcm: []const i16, out: []u8) []const u8 {
        std.debug.assert(pcm.len == e.samples() * e.channels and out.len >= max_out);
        if (e.frames == 0) e.blank();
        e.fed += e.samples();
        const rounds: usize = if (e.v1) 2 else 1;
        for (0..rounds) |g| e.granule(pcm[g * 576 * e.channels ..][0 .. 576 * e.channels], &e.parts[g]);

        // Two channels as they are, or as middle and difference.
        var use = &e.parts;
        var need: f32 = 0;
        for (e.parts[0..rounds]) |*l| for (l[0..e.channels]) |*p| {
            e.judge(p);
            need += p.need;
        };
        var middle = false;
        if (e.channels == 2) {
            var other: f32 = 0;
            for (e.parts[0..rounds], e.pair[0..rounds]) |*l, *m| {
                for (&l[0].x, &l[1].x, &m[0].x, &m[1].x) |a, b, *s, *d| {
                    s.* = (a + b) * std.math.sqrt1_2;
                    d.* = (a - b) * std.math.sqrt1_2;
                }
                for (m, l) |*p, *o| {
                    p.kind = o.kind;
                    e.judge(p);
                    other += p.need;
                }
            }
            if (other < need) {
                middle = true;
                use = &e.pair;
                need = other;
            }
        }

        const size = e.nextSize();
        const side = e.sideBytes();
        const mean: u32 = 8 * (size[0] - 4 - @as(u32, @intCast(side)));
        // A hard frame takes from what was saved, an easy one leaves some.
        e.usual = if (e.usual == 0) need else e.usual * 0.95 + need * 0.05;
        const ratio = need / @max(1, e.usual);
        const whole: f32 = @floatFromInt(mean);
        const kept: f32 = @floatFromInt(e.saved);
        const more = if (ratio > 1) @min(0.7 * kept, (ratio - 1) * 0.8 * whole) else -@min(0.25, 1 - ratio) * whole;
        var left: u32 = @intFromFloat(@max(0, whole + @max(more, kept - 0.9 * @as(f32, @floatFromInt(e.most_saved)))));
        left = @min(left, mean + e.saved);

        var w: Bits = .{ .out = e.main[e.main_n..] };
        const begin = e.saved / 8;
        var wait = &e.waits[e.waits_n];
        wait.* = .{ .n = 4 + side, .hole = size[0] - 4 - side };
        wait.b[0..4].* = e.top(size[1], middle);
        var s: Bits = .{ .out = wait.b[4..] };
        s.put(begin, if (e.v1) 9 else 8);
        s.put(0, if (e.v1) (if (e.channels == 1) 5 else 3) else @intCast(e.channels));
        if (e.v1) s.put(0, @intCast(4 * e.channels));
        var to_come = rounds * e.channels;
        for (use[0..rounds]) |*l| for (l[0..e.channels]) |*p| {
            const share = @as(f32, @floatFromInt(left)) * (p.need + 20) / (need + 20 * @as(f32, @floatFromInt(to_come)));
            to_come -= 1;
            need = @max(0, need - p.need);
            const room: u32 = @min(@as(u32, 4095), left, @as(u32, @intFromFloat(share)));
            const from = w.count();
            e.fit(p, room);
            e.write(&w, p, &e.best);
            const used: u32 = @intCast(w.count() - from);
            std.debug.assert(used == e.best.part2 + e.best.layout.bits and used <= 4095);
            left -|= used;
            e.tell(&s, p, &e.best, used);
        };
        s.whole();
        w.whole();
        const used: u32 = @intCast(w.count());
        e.saved = mean + e.saved - used;
        // More can not be kept: the rest is filled with nothing.
        while (e.saved > e.most_saved) {
            w.put(0, 8);
            e.saved -= 8;
        }
        e.main_n += w.at;
        e.waits_n += 1;
        e.frames += 1;
        return e.flush(out, false);
    }
    /// The bytes that are left, once all sound was given.
    pub fn end(e: *Encoder, out: []u8) []const u8 {
        return e.flush(out, true);
    }
    /// Frames to give behind the sound, of zeros, so that all of it comes out.
    pub fn tail(e: *const Encoder, sound: u64) u64 {
        const all = sound + delay + 529;
        const n = e.samples();
        return (all + n - 1) / n -| (sound + n - 1) / n;
    }
    /// The first frame of the file, which tells about the others and has no
    /// sound; `sound`: samples of a channel that are not filling.
    pub fn head(e: *const Encoder, sound: u64, out: *[1500]u8) []const u8 {
        const size = e.infoBytes();
        @memset(out[0..size], 0);
        out[0..4].* = e.top(0, false);
        var at = 4 + e.sideBytes();
        out[at..][0..4].* = "Info".*;
        // The number of frames and of bytes follow.
        out[at + 7] = 3;
        std.mem.writeInt(u32, out[at + 8 ..][0..4], e.frames, .big);
        std.mem.writeInt(u32, out[at + 12 ..][0..4], @intCast(@min(e.bytes, std.math.maxInt(u32))), .big);
        at += 16;
        out[at..][0..9].* = "sbai     ".*;
        const all = @as(u64, e.frames) * e.samples();
        const behind = @min(4095, all -| (sound + delay));
        std.mem.writeInt(u24, out[at + 21 ..][0..3], (@as(u24, delay) << 12) | @as(u24, @intCast(behind)), .big);
        return out[0..size];
    }
    fn infoBytes(e: *const Encoder) usize {
        return (if (e.v1) @as(usize, 144) else 72) * e.kbps * 1000 / e.rate;
    }
    /// The place of that first frame.
    fn blank(e: *Encoder) void {
        e.waits[0] = .{ .n = 0, .hole = 0 };
        e.bytes = 0;
        var room: [1500]u8 = undefined;
        const b = e.head(0, &room);
        // (its place in the file is written whole, as if it were sound)
        @memcpy(e.main[0..b.len], b);
        e.main_n = b.len;
        e.waits[0].hole = b.len;
        e.waits_n = 1;
    }
    /// Bytes of the next frame, and whether one was added to keep the rate.
    fn nextSize(e: *Encoder) struct { u32, u1 } {
        const over = (if (e.v1) @as(u32, 144) else 72) * e.kbps * 1000;
        e.carry += over % e.rate;
        const pad: u1 = @intFromBool(e.carry >= e.rate);
        if (pad == 1) e.carry -= e.rate;
        return .{ over / e.rate + pad, pad };
    }
    fn flush(e: *Encoder, out: []u8, all: bool) []const u8 {
        var n: usize = 0;
        var gone: usize = 0;
        var from: usize = 0;
        while (gone < e.waits_n) : (gone += 1) {
            const x = &e.waits[gone];
            const have = @min(x.hole, e.main_n - from);
            if (have < x.hole and !all) break;
            @memcpy(out[n..][0..x.n], x.b[0..x.n]);
            n += x.n;
            @memcpy(out[n..][0..have], e.main[from..][0..have]);
            @memset(out[n + have ..][0 .. x.hole - have], 0);
            n += x.hole;
            from += have;
        }
        std.mem.copyForwards(Waiting, e.waits[0 .. e.waits_n - gone], e.waits[gone..e.waits_n]);
        e.waits_n -= gone;
        std.mem.copyForwards(u8, e.main[0 .. e.main_n - from], e.main[from..e.main_n]);
        e.main_n -= from;
        e.bytes += n;
        return out[0..n];
    }

    // ── From samples to lines ──

    /// Takes 576 samples of each channel and gives the lines of those two
    /// granules before.
    fn granule(e: *Encoder, pcm: []const i16, to: *[2]Part) void {
        const next = (e.at + 2) % 3;
        var begins = false;
        for (0..e.channels) |c| {
            const x = &e.past[c];
            std.mem.copyForwards(f32, x[0..480], x[576..]);
            for (x[480..], 0..) |*v, i| v.* = @as(f32, @floatFromInt(pcm[i * e.channels + c])) / 32768;
            const loud = &e.loud[c];
            std.mem.copyForwards(f32, loud[0..6], loud[3..9]);
            loud[6..9].* = @splat(0);
            for (0..18) |t| {
                const newest = 480 + 32 * t + 31;
                var rows: [64]f32 = @splat(0);
                for (0..64) |i| for (0..8) |j| {
                    rows[i] += e.proto[64 * j + i] * x[newest - 64 * j - i];
                };
                const y: @Vector(64, f32) = rows;
                for (0..32) |b| {
                    const v = @reduce(.Add, y * @as(@Vector(64, f32), e.turn[b]));
                    e.sub[c][next][b][t] = if (t & b & 1 == 1) -v else v;
                    if (b >= 2) loud[6 + t / 6] += v * v;
                }
            }
            // Much louder than what was before it: it must not be heard early.
            for (5..8) |i| {
                const before = @max(loud[i - 1], loud[i - 2], 1e-5);
                if (loud[i] > 10 * before) begins = true;
            }
        }
        e.now_short = e.next_short;
        e.next_short = begins;
        const kind: u2 = if (e.now_short or (e.last_kind == 2 and e.next_short)) 2 else if (e.next_short) 1 else if (e.last_kind == 2) 3 else 0;
        e.last_kind = kind;
        for (0..e.channels) |c| {
            to[c].kind = kind;
            e.transform(&e.sub[c][e.at], &e.sub[c][(e.at + 1) % 3], kind, &to[c].x);
            @memset(to[c].x[e.limitOf(kind)..], 0);
        }
        e.at = (e.at + 1) % 3;
    }
    /// Where the lines end that are written.
    fn limitOf(e: *const Encoder, kind: u2) usize {
        if (kind != 2) return e.limit;
        // Whole bands: their three windows stand one after the other.
        var at: usize = 0;
        for (mp3.short_bands[e.row]) |w| {
            if (at + 3 * @as(usize, w) > e.limit + 3 * @as(usize, w) / 2) break;
            at += 3 * @as(usize, w);
        }
        return @min(at, 576);
    }
    fn transform(e: *const Encoder, before: *const [32][18]f32, now: *const [32][18]f32, kind: u2, x: *[576]f32) void {
        for (0..32) |b| {
            var z: [36]f32 = undefined;
            z[0..18].* = before[b];
            z[18..].* = now[b];
            if (kind == 2) {
                for (0..3) |w| {
                    const y = @as(@Vector(12, f32), z[6 + 6 * w ..][0..12].*) * @as(@Vector(12, f32), e.shapes[2][0..12].*);
                    for (0..6) |k| x[18 * b + 3 * k + w] = @reduce(.Add, y * @as(@Vector(12, f32), e.cos12[k]));
                }
            } else {
                const y = @as(@Vector(36, f32), z) * @as(@Vector(36, f32), e.shapes[kind]);
                for (0..18) |k| x[18 * b + k] = @reduce(.Add, y * @as(@Vector(36, f32), e.cos36[k]));
            }
        }
        if (kind != 2) {
            // Where two bands of the filter overlap: the reader's turn backwards.
            for (1..32) |b| for (mp3.folds, 0..) |k, i| {
                const cs = 1 / @sqrt(1 + k * k);
                const up = x[18 * b - 1 - i];
                const dn = x[18 * b + i];
                x[18 * b - 1 - i] = (up + dn * k) * cs;
                x[18 * b + i] = (dn - up * k) * cs;
            };
            return;
        }
        // The windows of a band one after the other.
        var at: usize = 0;
        for (mp3.short_bands[e.row]) |w| {
            var row: [3 * 80]f32 = undefined;
            for (0..w) |k| for (0..3) |j| {
                row[j * w + k] = x[at + 3 * k + j];
            };
            @memcpy(x[at..][0 .. 3 * @as(usize, w)], row[0 .. 3 * @as(usize, w)]);
            at += 3 * @as(usize, w);
        }
    }

    // ── What is heard ──

    fn widths(e: *const Encoder, kind: u2, out: *[39]u8) []const u8 {
        if (kind != 2) {
            out[0..22].* = mp3.long_bands[e.row];
            return out[0..22];
        }
        for (mp3.short_bands[e.row], 0..) |w, i| out[3 * i ..][0..3].* = @splat(w);
        return out;
    }
    fn judge(e: *const Encoder, p: *Part) void {
        var room: [39]u8 = undefined;
        const wide = e.widths(p.kind, &room);
        var power: [39]f32 = undefined;
        var clear: [39]f32 = undefined;
        var at: usize = 0;
        for (wide, 0..) |w, i| {
            const x = p.x[at..][0..w];
            at += w;
            var sum: f32 = 0;
            var logs: f32 = 0;
            for (x) |v| {
                sum += v * v;
                logs += @log2(v * v + 1e-12);
            }
            power[i] = sum;
            // A tone stands out of its band; noise fills it (about 6 dB).
            const n: f32 = @floatFromInt(w);
            const flat = 3.01 * (@log2(sum / n + 1e-12) - logs / n);
            clear[i] = std.math.clamp((flat - 6) / 14, 0, 1);
        }
        p.need = 0;
        for (wide, 0..) |w, i| {
            const n: f32 = @floatFromInt(w);
            var covered: f32 = 0;
            var quiet: f32 = undefined;
            if (p.kind == 2) {
                covered = power[i] * 0.1;
                quiet = e.faint_short[i / 3] * n;
            } else {
                for (power[0..22], e.cover[i], clear[0..22]) |v, k, tone| covered += v * k * @exp2(-(9 + 11 * tone) / 3.01);
                quiet = e.faint_long[i] * n;
            }
            p.allow[i] = @max(covered, quiet, 1e-12);
            if (power[i] > p.allow[i]) p.need += n * 0.5 * @log2(1 + power[i] / p.allow[i]);
        }
    }

    // ── The two loops ──

    /// The best that `room` bits give, in `best`.
    fn fit(e: *Encoder, p: *const Part, room: u32) void {
        e.best = .{};
        var top_: f32 = 0;
        for (p.x) |v| top_ = @max(top_, @abs(v));
        if (top_ < 1e-7 or room < 8) return;
        var wide_: [39]u8 = undefined;
        const wide = e.widths(p.kind, &wide_);
        // The last band, or the last of each window, has no scale of its own.
        const scaled: usize = if (p.kind == 2) 36 else 21;
        var root: [576]f32 = undefined;
        for (&root, p.x) |*r, v| {
            const a = @abs(v);
            r.* = @sqrt(a * @sqrt(a));
        }
        var least = std.math.inf(f32);
        const t = &e.trial;
        t.* = .{};
        for (0..24) |_| {
            if (!e.pack(t, p.kind)) {
                if (t.coarse) break;
                // Steps twice as large reach further.
                t.coarse = true;
                for (&t.scales) |*s| s.* = (s.* + 1) / 2;
                if (!e.pack(t, p.kind)) break;
            }
            if (t.part2 + 8 > room) break;
            const step: f32 = if (t.coarse) 0.75 else 0.375;
            var amp: [576]f32 = undefined;
            var at: usize = 0;
            for (wide, 0..) |w, i| {
                const k = @exp2(step * @as(f32, @floatFromInt(t.scales[i])));
                for (amp[at..][0..w], root[at..][0..w]) |*a, r| a.* = r * k;
                at += w;
            }
            e.search(t, &amp, p.kind, room - t.part2);
            if (t.layout.bits > room - t.part2) break;
            var bad: [39]f32 = undefined;
            var sum: f32 = 0;
            var worst: f32 = 0;
            at = 0;
            for (wide, 0..) |w, i| {
                const s = @as(i32, t.scales[i]) * (if (t.coarse) @as(i32, 4) else 2);
                const k = @exp2(@as(f32, @floatFromInt(@as(i32, t.gain) - 210 - s)) / 4);
                var noise: f32 = 0;
                for (p.x[at..][0..w], t.q[at..][0..w]) |v, q| {
                    const d = @abs(v) - e.pow43[q] * k;
                    noise += d * d;
                }
                at += w;
                bad[i] = noise / p.allow[i];
                if (bad[i] > 1) sum += @log2(bad[i]);
                if (i < scaled) worst = @max(worst, bad[i]);
            }
            if (sum < least) {
                least = sum;
                e.best = t.*;
            }
            if (worst <= 1) break;
            // The bands with the most noise get finer steps.
            const from = @max(1, @sqrt(worst));
            var all = true;
            for (t.scales[0..scaled], bad[0..scaled]) |*s, b| {
                if (b >= from) s.* += 1;
                if (s.* == 0) all = false;
            }
            if (all) break;
        }
        if (least == std.math.inf(f32)) {
            // Too few bits for scales: without them.
            t.* = .{};
            e.search(t, &root, p.kind, room);
            e.best = t.*;
        }
        e.best.layout = e.measure(&e.best.q, p.kind, true);
    }
    /// How the scales are written. False: one is too large for that.
    fn pack(e: *const Encoder, t: *Coded, kind: u2) bool {
        const ends: [4]usize = if (e.v1) (if (kind == 2) .{ 18, 36, 36, 36 } else .{ 11, 21, 21, 21 }) else if (kind == 2) .{ 9, 18, 27, 36 } else .{ 6, 11, 16, 21 };
        var bits: [4]u5 = undefined;
        var from: usize = 0;
        for (ends, &bits) |end_, *b| {
            var top_: u8 = 0;
            for (t.scales[from..end_]) |s| top_ = @max(top_, s);
            from = end_;
            b.* = if (top_ == 0) 0 else @as(u5, std.math.log2_int(u8, top_)) + 1;
        }
        if (e.v1) {
            const n = [2]u32{ @intCast(ends[0]), @intCast(ends[1] - ends[0]) };
            var best: u32 = std.math.maxInt(u32);
            for (sizes, 0..) |s, k| {
                if (s[0] < bits[0] or s[1] < bits[1]) continue;
                const all = s[0] * n[0] + s[1] * n[1];
                if (all >= best) continue;
                best = all;
                t.compress = @intCast(k);
            }
            t.part2 = best;
            return best != std.math.maxInt(u32);
        }
        if (bits[0] > 4 or bits[1] > 4 or bits[2] > 3 or bits[3] > 3) return false;
        t.compress = ((@as(u32, bits[0]) * 5 + bits[1]) << 4) | (@as(u32, bits[2]) << 2) | bits[3];
        t.part2 = 0;
        from = 0;
        for (ends, bits) |end_, b| {
            t.part2 += @as(u32, @intCast(end_ - from)) * b;
            from = end_;
        }
        return true;
    }
    /// Bits for the scales of the first and the second half.
    const sizes = [16][2]u8{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 3, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 1, 3 }, .{ 2, 1 }, .{ 2, 2 }, .{ 2, 3 }, .{ 3, 1 }, .{ 3, 2 }, .{ 3, 3 }, .{ 4, 2 }, .{ 4, 3 } };

    /// The finest step of all whose numbers go into `room` bits.
    fn search(e: *const Encoder, t: *Coded, amp: *const [576]f32, kind: u2, room: u32) void {
        var lo: u32 = 0;
        var hi: u32 = 255;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (rounded(amp, mid, &t.q) and e.measure(&t.q, kind, false).bits <= room) hi = mid else lo = mid + 1;
        }
        t.gain = @intCast(lo);
        _ = rounded(amp, lo, &t.q);
        t.layout = e.measure(&t.q, kind, false);
    }
    /// False: a number is larger than can be written.
    fn rounded(amp: *const [576]f32, gain: u32, q: *[576]u16) bool {
        const V = @Vector(16, f32);
        const k: V = @splat(@exp2(-0.1875 * (@as(f32, @floatFromInt(gain)) - 210)));
        const half: V = @splat(0.4054);
        const cap: V = @splat(8206);
        var top_: f32 = 0;
        var i: usize = 0;
        while (i < 576) : (i += 16) {
            const y = @as(V, amp[i..][0..16].*) * k + half;
            top_ = @max(top_, @reduce(.Max, y));
            const whole: @Vector(16, u16) = @intFromFloat(@min(y, cap));
            q[i..][0..16].* = whole;
        }
        return top_ < 8192;
    }

    // ── Numbers as codes ──

    /// `exact`: all ways to divide the pairs are tried, not one.
    fn measure(e: *const Encoder, q: *const [576]u16, kind: u2, exact: bool) Layout {
        var l: Layout = .{};
        var n: usize = 576;
        while (n > 0 and q[n - 1] == 0 and q[n - 2] == 0) n -= 2;
        l.end = n;
        var ones: u32 = 0;
        var fours: u32 = 0;
        while (n >= 4) : (n -= 4) {
            const v = q[n - 4 ..][0..4];
            if ((v[0] | v[1] | v[2] | v[3]) > 1) break;
            const c = (v[0] << 3) | (v[1] << 2) | (v[2] << 1) | v[3];
            const signs = @popCount(c);
            ones += quads.size[c] + signs;
            fours += 4 + @as(u32, signs);
        }
        l.big = n;
        l.quads = @intFromBool(fours < ones);
        const last = @min(ones, fours);
        l.bits = last;
        if (n == 0) return l;
        if (kind != 0) {
            // Two regions, and where they meet is fixed.
            var meet: usize = 0;
            if (kind == 2) {
                for (mp3.short_bands[e.row][0..3]) |w| meet += 3 * @as(usize, w);
            } else for (mp3.long_bands[e.row][0..8]) |w| {
                meet += w;
            }
            const first = tableFor(q[0..@min(meet, n)]);
            const second = tableFor(q[@min(meet, n)..n]);
            l.tables = .{ first.table, second.table, 0 };
            l.bits += first.bits + second.bits;
            return l;
        }
        var ends: [23]usize = undefined;
        ends[0] = 0;
        for (mp3.long_bands[e.row], 0..) |w, i| ends[i + 1] = ends[i] + w;
        var bands: usize = 1;
        while (ends[bands] < n) bands += 1;
        if (!exact) {
            const a = @max(1, bands / 3);
            const b = std.math.clamp((bands - a) / 2, 1, 8);
            return divided(l, q, &ends, a, b);
        }
        var best: Layout = .{ .bits = std.math.maxInt(u32) };
        for (1..@as(usize, @min(16, bands)) + 1) |a| {
            for (1..9) |b| {
                if (a + b > 22) break;
                const now = divided(l, q, &ends, a, b);
                if (now.bits < best.bits) best = now;
                if (a + b >= bands) break;
            }
        }
        return best;
    }
    fn divided(l: Layout, q: *const [576]u16, ends: *const [23]usize, a: usize, b: usize) Layout {
        var x = l;
        const one = @min(l.big, ends[a]);
        const two = @min(l.big, ends[@min(22, a + b)]);
        const parts_ = [3]Table{ tableFor(q[0..one]), tableFor(q[one..two]), tableFor(q[two..l.big]) };
        for (parts_, &x.tables) |p, *t| {
            t.* = p.table;
            x.bits += p.bits;
        }
        x.a = @intCast(a - 1);
        x.b = @intCast(b - 1);
        return x;
    }

    fn write(e: *const Encoder, w: *Bits, p: *const Part, c: *const Coded) void {
        if (c.part2 != 0) {
            const long = p.kind != 2;
            if (e.v1) {
                const cut: usize = if (long) 11 else 18;
                for (c.scales[0..if (long) 21 else 36], 0..) |s, i| w.put(s, @intCast(sizes[c.compress][if (i < cut) 0 else 1]));
            } else {
                const k = c.compress;
                const each: usize = 9;
                for (c.scales[0..if (long) 21 else 36], 0..) |s, i| {
                    const g: usize = if (!long) i / each else if (i < 6) 0 else if (i < 11) 1 else if (i < 16) 2 else 3;
                    w.put(s, @intCast(([4]u32{ (k >> 4) / 5, (k >> 4) % 5, (k >> 2) & 3, k & 3 })[g]));
                }
            }
        }
        const l = &c.layout;
        var edges: [2]usize = @splat(0);
        if (p.kind == 0) {
            for (mp3.long_bands[e.row], 0..) |x, i| {
                if (i <= l.a) edges[0] += x;
                if (i <= @as(usize, l.a) + l.b + 1) edges[1] += x;
            }
        } else {
            if (p.kind == 2) {
                for (mp3.short_bands[e.row][0..3]) |x| edges[0] += 3 * @as(usize, x);
            } else for (mp3.long_bands[e.row][0..8]) |x| {
                edges[0] += x;
            }
            edges[1] = 576;
        }
        var i: usize = 0;
        while (i < l.big) : (i += 2) {
            const table = l.tables[if (i < edges[0]) 0 else if (i < edges[1]) 1 else 2];
            if (table == 0) continue;
            const book = &books[mp3.books_of[table]];
            const more: u6 = @intCast(mp3.more[table]);
            const two = [2]u32{ c.q[i], c.q[i + 1] };
            const at = 16 * @as(usize, @min(two[0], 15)) + @min(two[1], 15);
            w.put(book.code[at], @intCast(book.size[at]));
            for (two, p.x[i..][0..2]) |v, x| {
                if (v >= 15 and more != 0) w.put(v - 15, more);
                if (v != 0) w.put(@intFromBool(x < 0), 1);
            }
        }
        while (i < l.end) : (i += 4) {
            const v = c.q[i..][0..4];
            const k: u32 = (@as(u32, v[0]) << 3) | (@as(u32, v[1]) << 2) | (@as(u32, v[2]) << 1) | v[3];
            if (l.quads == 1) w.put(15 - k, 4) else w.put(quads.code[k], @intCast(quads.size[k]));
            for (v, p.x[i..][0..4]) |n, x| if (n != 0) w.put(@intFromBool(x < 0), 1);
        }
    }
    /// What stands at the beginning of the frame about this part.
    fn tell(e: *const Encoder, s: *Bits, p: *const Part, c: *const Coded, bits: u32) void {
        const l = &c.layout;
        s.put(bits, 12);
        s.put(@intCast(l.big / 2), 9);
        s.put(c.gain, 8);
        s.put(c.compress, if (e.v1) 4 else 9);
        s.put(@intFromBool(p.kind != 0), 1);
        if (p.kind != 0) {
            s.put(p.kind, 2);
            s.put(0, 1);
            for (l.tables[0..2]) |x| s.put(x, 5);
            s.put(0, 9);
        } else {
            for (l.tables) |x| s.put(x, 5);
            s.put(l.a, 4);
            s.put(l.b, 3);
        }
        if (e.v1) s.put(0, 1);
        s.put(@intFromBool(c.coarse), 1);
        s.put(l.quads, 1);
    }
};

const Table = struct { table: u5, bits: u32 };
/// The table that writes these pairs shortest.
fn tableFor(q: []const u16) Table {
    var top_: u16 = 0;
    for (q) |v| top_ = @max(top_, v);
    if (top_ == 0) return .{ .table = 0, .bits = 0 };
    var best: Table = .{ .table = 0, .bits = std.math.maxInt(u32) };
    const some: []const u5 = switch (top_) {
        1 => &.{ 1, 2 },
        2 => &.{ 2, 3 },
        3 => &.{ 5, 6 },
        4, 5 => &.{ 7, 8, 9 },
        6, 7 => &.{ 10, 11, 12 },
        8...15 => &.{ 13, 15 },
        else => {
            for ([2]u5{ 16, 24 }) |from| {
                var t = from;
                while ((@as(u32, 1) << @as(u5, @intCast(mp3.more[t]))) <= top_ - 15) t += 1;
                const bits = lengthOf(q, t);
                if (bits < best.bits) best = .{ .table = t, .bits = bits };
            }
            return best;
        },
    };
    for (some) |t| {
        const bits = lengthOf(q, t);
        if (bits < best.bits) best = .{ .table = t, .bits = bits };
    }
    return best;
}
fn lengthOf(q: []const u16, table: u5) u32 {
    const b = &books[mp3.books_of[table]];
    const more: u32 = mp3.more[table];
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < q.len) : (i += 2) {
        const x: usize = @min(q[i], 15);
        const y: usize = @min(q[i + 1], 15);
        sum += b.whole[16 * x + y];
        if (more != 0) sum += more * (@as(u32, @intFromBool(x == 15)) + @intFromBool(y == 15));
    }
    return sum;
}
const Book = struct {
    code: [256]u32,
    size: [256]u8,
    /// The size with the signs of both numbers.
    whole: [256]u8,
};
/// The reader's lists, by what is written.
const books = blk: {
    @setEvalBranchQuota(1_000_000);
    var all: [mp3.codes.len]Book = undefined;
    for (mp3.codes, &all) |s, *b| {
        b.* = .{ .code = @splat(0), .size = @splat(0), .whole = @splat(0) };
        var at: u32 = 0;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '\n') {
                i += 1;
                continue;
            }
            const x = digit(s[i]);
            const y = digit(s[i + 1]);
            const size = s[i + 2] - '`';
            const k = 16 * @as(usize, x) + y;
            b.code[k] = at >> (19 - size);
            b.size[k] = size;
            b.whole[k] = size + @intFromBool(x != 0) + @intFromBool(y != 0);
            at += 1 << (19 - size);
            i += 3;
        }
    }
    break :blk all;
};
const quads = books[mp3.codes.len - 1];
fn digit(c: u8) u8 {
    return if (c <= '9') c - '0' else c - 'a' + 10;
}

const Bits = struct {
    out: []u8,
    at: usize = 0,
    held: u64 = 0,
    n: u6 = 0,

    fn put(w: *Bits, v: u32, bits: u6) void {
        std.debug.assert(bits <= 32 and @as(u64, v) >> bits == 0);
        w.held = (w.held << bits) | v;
        w.n += bits;
        while (w.n >= 8) {
            w.n -= 8;
            w.out[w.at] = @truncate(w.held >> w.n);
            w.at += 1;
        }
    }
    fn whole(w: *Bits) void {
        if (w.n != 0) w.put(0, 8 - w.n);
    }
    fn count(w: *const Bits) usize {
        return 8 * w.at + w.n;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const T = struct {
    var e: Encoder = undefined;
    var d: mp3.Decoder = .{};
    var file: [400_000]u8 = undefined;
    var pcm: [2 * 60_000]i16 = undefined;
    var room: [20_000]u32 = undefined;
    var out: [2][mp3.most]f32 = undefined;

    /// `sound` of these samples written and read again; how much of the first
    /// is above what is wrong, in dB.
    fn round(rate: u32, channels: usize, kbps: u32, n: usize) !f64 {
        try testing.expect(e.init(rate, channels, kbps));
        const each = e.samples() * channels;
        var buf: [max_out]u8 = undefined;
        var at: usize = 0;
        var from: usize = 0;
        const all = n * channels;
        var frames = (all + each - 1) / each + @as(usize, @intCast(e.tail(n)));
        while (frames > 0) : (frames -= 1) {
            var part: [2 * most]i16 = @splat(0);
            const have = @min(each, all -| from);
            @memcpy(part[0..have], pcm[from..][0..have]);
            from += have;
            const b = e.frame(part[0..each], &buf);
            @memcpy(file[at..][0..b.len], b);
            at += b.len;
        }
        const b = e.end(&buf);
        @memcpy(file[at..][0..b.len], b);
        at += b.len;
        var first: [1500]u8 = undefined;
        const h = e.head(n, &first);
        @memcpy(file[0..h.len], h);

        const f = mp3.File.open(file[0..at], &room) orelse return error.NotMp3;
        try testing.expectEqual(@as(u64, n), f.samples);
        try testing.expect(f.head.rate == rate and f.head.channels == channels);
        d.init();
        var err: f64 = 0;
        var sum: f64 = 0;
        var time: usize = 0;
        for (0..f.at.len) |i| {
            const k = d.frame(f.frame(i), &out);
            for (0..k) |j| {
                const s = @as(i64, @intCast(time + j)) - f.skip;
                if (s < 0 or s >= n) continue;
                for (0..channels) |c| {
                    const want = @as(f64, @floatFromInt(pcm[@as(usize, @intCast(s)) * channels + c])) / 32768;
                    err += (out[c][j] - want) * (out[c][j] - want);
                    sum += want * want;
                }
            }
            time += k;
        }
        // The rate that was asked for, to a frame (the first tells of the others and has no sound).
        const long = @as(f64, @floatFromInt((f.at.len + 1) * e.samples())) / @as(f64, @floatFromInt(rate));
        try testing.expect(@abs(@as(f64, @floatFromInt(at)) * 8 / long / 1000 - @as(f64, @floatFromInt(e.kbps))) < 0.05 * @as(f64, @floatFromInt(e.kbps)));
        return 10 * @log10(sum / err);
    }
    fn tones(rate: u32, channels: usize, n: usize) void {
        for (0..n) |i| {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate));
            const w = 2 * std.math.pi * t;
            for (0..channels) |c| {
                const v = if (c == 0) 0.4 * @sin(440 * w) + 0.1 * @sin(2500 * w) else 0.3 * @sin(440 * w) + 0.2 * @sin(700 * w);
                pcm[i * channels + c] = @intFromFloat(v * 32767);
            }
        }
    }
};
test "mp3: tones come back in time and nearly as they were, at every rate" {
    for ([_]u32{ 44100, 48000, 32000, 22050, 24000, 16000, 12000, 8000 }) |rate| {
        T.tones(rate, 1, rate);
        const one = try T.round(rate, 1, 96, rate);
        T.tones(rate, 2, rate);
        const two = try T.round(rate, 2, 160, rate);
        if (one < 20 or two < 20) {
            std.debug.print("at {d}: only {d:.1} and {d:.1} dB\n", .{ rate, one, two });
            return error.SoundsWrong;
        }
    }
}
test "mp3: blows in silence, noise, silence alone, and very short sounds" {
    var r = std.Random.DefaultPrng.init(9);
    @memset(&T.pcm, 0);
    for (0..40_000) |i| {
        const into: f64 = @floatFromInt(i % 9000);
        T.pcm[i] = @intFromFloat(20_000 * @exp(-into / 300) * (r.random().float(f64) * 2 - 1));
    }
    // Before each blow it stays quiet: that is what short windows are for.
    try testing.expect(try T.round(44100, 1, 128, 40_000) > 6);
    var before: f64 = 0;
    const f = mp3.File.open(&T.file, &T.room).?;
    T.d.init();
    var time: usize = 0;
    for (0..@min(f.at.len, 30)) |i| {
        const k = T.d.frame(f.frame(i), &T.out);
        for (0..k) |j| {
            const s = @as(i64, @intCast(time + j)) - f.skip;
            if (s >= 9000 - 1200 and s < 9000 - 300) before = @max(before, @abs(T.out[0][j]));
        }
        time += k;
    }
    try testing.expect(before < 0.02);
    for (&T.pcm) |*v| v.* = r.random().int(i16);
    _ = try T.round(48000, 2, 320, 30_000);
    _ = try T.round(24000, 1, 32, 30_000);
    @memset(&T.pcm, 0);
    _ = try T.round(44100, 2, 128, 5000);
    T.tones(48000, 1, 100);
    _ = try T.round(48000, 1, 128, 100);
}
test "mp3: tables are the reader's, and bit rates that there are" {
    // The pair 1, 1 in table 1 has three bits, 0 0 0.
    try testing.expect(books[0].size[17] == 3 and books[0].code[17] == 0 and books[0].code[0] == 1 and books[0].size[0] == 1);
    try testing.expectEqual(@as(u32, 128), kbpsFor(44100, 150));
    try testing.expectEqual(@as(u32, 160), kbpsFor(24000, 320));
    try testing.expectEqual(@as(u32, 32), kbpsFor(48000, 8));
    try testing.expect(takes(22050) and !takes(40000));
}
