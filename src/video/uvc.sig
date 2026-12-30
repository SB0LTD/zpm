//! USB Video Class cameras (UVC 1.0, 1.1 and 1.5), without the USB host
//! under them: what a camera's configuration descriptor offers, which mode
//! to ask it for, the PROBE/COMMIT negotiation's bytes, and the payloads it
//! then sends put back together as frames.
//!
//! Written from "Universal Serial Bus Device Class Definition for Video
//! Devices" 1.5 and its payload documents (Uncompressed, Motion JPEG), with
//! Linux's uvcvideo as the map of what cameras really do.
//!
//! A device may hold several cameras (a laptop's colour one and the infrared
//! one that knows its owner's face) and other things beside them: each
//! VideoControl interface is one `Camera`. `best` is the colour one.
//!
//! No heap, no globals: everything is in the caller's structs. The bytes
//! come from a device: every length in them is checked.
const std = @import("std");

pub const CLASS_VIDEO = 0x0e;
pub const SUB_CONTROL = 1;
pub const SUB_STREAMING = 2;

const D_INTERFACE = 4;
const D_ENDPOINT = 5;
const D_CS_INTERFACE = 0x24;
const D_SS_COMPANION = 0x30;

const VC_HEADER = 1;
const VS_INPUT_HEADER = 1;
const VS_FORMAT_UNCOMPRESSED = 4;
const VS_FRAME_UNCOMPRESSED = 5;
const VS_FORMAT_MJPEG = 6;
const VS_FRAME_MJPEG = 7;

/// Class requests, and the controls of a streaming interface (wValue is
/// the control << 8, wIndex the interface).
pub const SET_CUR = 0x01;
pub const GET_CUR = 0x81;
pub const VS_PROBE = 0x0100;
pub const VS_COMMIT = 0x0200;

fn rd16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn rd32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

// ── What a camera offers ────────────────────────────────────────────────────

pub const Pixels = enum {
    mjpeg,
    yuy2,
    uyvy,
    nv12,
    i420,
    /// Eight bits of brightness alone: an infrared camera's.
    grey,
    /// Something this file does not turn into a picture (H.264, RGB, raw
    /// sensor data, the odd vendor format).
    other,

    pub fn colour(p: Pixels) bool {
        return p != .grey and p != .other;
    }

    /// A frame's bytes; 0 for one whose size varies.
    pub fn bytes(p: Pixels, w: u32, h: u32) u32 {
        return switch (p) {
            .yuy2, .uyvy => w * h * 2,
            .nv12, .i420 => w * h * 3 / 2,
            .grey => w * h,
            .mjpeg, .other => 0,
        };
    }
};

/// The media format GUIDs all end so; the first four bytes are the FourCC
/// or the D3DFORMAT number.
const GUID_TAIL = [12]u8{ 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 };

fn pixelsOf(guid: *const [16]u8) Pixels {
    const four = guid[0..4];
    const known = [_]struct { [4]u8, Pixels }{
        .{ "YUY2".*, .yuy2 }, .{ "UYVY".*, .uyvy }, .{ "NV12".*, .nv12 },
        .{ "I420".*, .i420 }, .{ "Y800".*, .grey }, .{ "Y8  ".*, .grey },
        .{ "GREY".*, .grey },
    };
    if (std.mem.eql(u8, guid[4..], &GUID_TAIL)) {
        for (known) |k| if (std.mem.eql(u8, four, &k[0])) return k[1];
    }
    // KSDATAFORMAT_SUBTYPE_L8_IR (D3DFMT_L8 = 50, second group 2)
    if (rd32(guid, 0) == 50) return .grey;
    // (a camera whose YUY2 has other bytes after the FourCC: iSight's kin)
    if (std.mem.eql(u8, four, "YUY2")) return .yuy2;
    return .other;
}

pub const Mode = struct {
    pixels: Pixels = .other,
    format: u8 = 0,
    frame: u8 = 0,
    w: u16 = 0,
    h: u16 = 0,
    /// The time between frames asked for, in units of 100 ns: the fastest
    /// that is no faster than 30 a second, else the slowest there is.
    interval: u32 = 0,
    /// The largest frame, as the descriptor says (0: it does not).
    max_bytes: u32 = 0,

    pub fn fps(m: Mode) u32 {
        return if (m.interval == 0) 0 else (10_000_000 + m.interval / 2) / m.interval;
    }
};

/// 30 frames a second. (Cameras say 333333, 333332 or 333334.)
const WISH: u32 = 333_333;
const WISH_MIN: u32 = 333_000;

/// An alternate setting of the streaming interface and its endpoint. A
/// camera that streams over bulk has it in alternate 0.
pub const Alternate = struct {
    alt: u8 = 0,
    address: u8 = 0,
    attributes: u8 = 0,
    /// One packet's bytes.
    packet: u16 = 0,
    /// Packets in one service interval: a high-speed endpoint's
    /// transactions a microframe, or a SuperSpeed one's burst.
    packets: u8 = 1,
    interval: u8 = 1,
    /// SuperSpeed: bMaxBurst and Mult (0: neither).
    burst: u8 = 0,
    mult: u8 = 0,
    /// The most one service interval carries.
    bytes: u32 = 0,

    pub fn bulk(a: Alternate) bool {
        return a.attributes & 3 == 2;
    }
};

pub const MAX_MODES = 64;
pub const MAX_ALTS = 24;
pub const MAX_CAMERAS = 4;

pub const Camera = struct {
    /// bcdUVC: 0x0100, 0x0110 or 0x0150.
    version: u16 = 0,
    control: u8 = 0,
    streaming: u8 = 0,
    modes: [MAX_MODES]Mode = undefined,
    nmodes: u8 = 0,
    alts: [MAX_ALTS]Alternate = undefined,
    nalts: u8 = 0,

    pub fn modeList(c: *const Camera) []const Mode {
        return c.modes[0..c.nmodes];
    }

    pub fn altList(c: *const Camera) []const Alternate {
        return c.alts[0..c.nalts];
    }

    /// Bytes of PROBE and COMMIT (UVC 1.5, 4.3.1.1).
    pub fn controlBytes(c: *const Camera) u8 {
        return if (c.version >= 0x0150) 48 else if (c.version >= 0x0110) 34 else 26;
    }

    /// How likely this is the camera to look through: 0 for one that shows
    /// no colour picture. MJPEG tells a colour camera from an infrared one
    /// that calls its grey picture YUY2 (Windows Hello cameras do).
    pub fn score(c: *const Camera) u32 {
        var best_area: u32 = 0;
        var mjpeg = false;
        for (c.modeList()) |m| {
            if (!m.pixels.colour()) continue;
            best_area = @max(best_area, @as(u32, m.w) * m.h);
            if (m.pixels == .mjpeg) mjpeg = true;
        }
        if (best_area == 0 or c.nalts == 0) return 0;
        return @min(best_area / 1000, 0x3fff_ffff) + 1 + if (mjpeg) @as(u32, 0x4000_0000) else 0;
    }
};

pub const Cameras = struct {
    list: [MAX_CAMERAS]Camera = undefined,
    n: u8 = 0,

    /// The colour camera, or null when none shows one.
    pub fn best(c: *const Cameras) ?*const Camera {
        var found: ?*const Camera = null;
        for (c.list[0..c.n]) |*k| {
            if (k.score() > if (found) |f| f.score() else 0) found = k;
        }
        return found;
    }
};

/// Every camera in `cfg` (a configuration descriptor, all of it), into
/// `out`. `speed` as xHCI numbers it: 1 full, 3 high, 4 and up SuperSpeed.
pub fn parse(cfg: []const u8, speed: u8, out: *Cameras) void {
    out.n = 0;
    var i: usize = 0;
    // (the control interfaces first, so a streaming interface finds its
    // camera wherever it stands)
    var links: [MAX_CAMERAS][16]u8 = undefined;
    var nlinks: [MAX_CAMERAS]u8 = @splat(0);
    var in_control = false;
    while (next(cfg, &i)) |d| {
        if (d[1] == D_INTERFACE and d.len >= 9) {
            in_control = d[5] == CLASS_VIDEO and d[6] == SUB_CONTROL and d[3] == 0;
            if (in_control) {
                if (out.n == MAX_CAMERAS) break;
                out.list[out.n] = .{ .control = d[2] };
                out.n += 1;
            }
        } else if (in_control and d[1] == D_CS_INTERFACE and d.len >= 12 and d[2] == VC_HEADER) {
            const k = out.n - 1;
            out.list[k].version = rd16(d, 3);
            const n = @min(@min(@as(usize, d[11]), d.len - 12), 16);
            @memcpy(links[k][0..n], d[12..][0..n]);
            nlinks[k] = @intCast(n);
        }
    }
    for (out.list[0..out.n], 0..) |*c, k| {
        // (one with several streaming interfaces: the best of them)
        var top: Camera = c.*;
        var top_score: u32 = 0;
        for (links[k][0..nlinks[k]]) |iface| {
            var try_one = c.*;
            streams(cfg, iface, speed, &try_one);
            const s = try_one.score() * 2 + @intFromBool(try_one.nmodes > 0);
            if (s > top_score) {
                top_score = s;
                top = try_one;
            }
        }
        c.* = top;
    }
}

fn next(cfg: []const u8, i: *usize) ?[]const u8 {
    if (i.* + 2 > cfg.len) return null;
    const len = cfg[i.*];
    if (len < 2 or i.* + len > cfg.len) return null;
    const d = cfg[i.*..][0..len];
    i.* += len;
    return d;
}

/// Streaming interface `iface` of `cfg`: its modes and its alternates.
fn streams(cfg: []const u8, iface: u8, speed: u8, c: *Camera) void {
    c.streaming = iface;
    c.nmodes = 0;
    c.nalts = 0;
    var i: usize = 0;
    var here = false;
    var alt: u8 = 0;
    var pixels: Pixels = .other;
    var format: u8 = 0;
    var framed: u8 = 0; // the frame descriptors' subtype that belong to `format`
    var cur: ?*Alternate = null;
    while (next(cfg, &i)) |d| {
        switch (d[1]) {
            D_INTERFACE => {
                here = d.len >= 9 and d[2] == iface and d[5] == CLASS_VIDEO and d[6] == SUB_STREAMING;
                if (here) alt = d[3];
                cur = null;
            },
            D_ENDPOINT => {
                cur = null;
                if (!here or d.len < 7 or c.nalts == MAX_ALTS) continue;
                const kind = d[3] & 3;
                // (IN, isochronous or bulk: not the still image's button)
                if (d[2] & 0x80 == 0 or (kind != 1 and kind != 2)) continue;
                const w = rd16(d, 4);
                const extra: u8 = if (speed == 3 and kind == 1) @intCast((w >> 11) & 3) else 0;
                if (extra == 3 or w & 0x7ff == 0) continue;
                const a = &c.alts[c.nalts];
                a.* = .{ .alt = alt, .address = d[2], .attributes = d[3], .packet = w & 0x7ff, .packets = extra + 1, .interval = @max(d[6], 1) };
                a.bytes = @as(u32, a.packet) * a.packets;
                c.nalts += 1;
                cur = a;
            },
            D_SS_COMPANION => if (cur) |a| {
                if (d.len < 6) continue;
                a.burst = @min(d[2], 15);
                a.packets = a.burst + 1;
                if (!a.bulk()) {
                    a.mult = @min(d[3] & 3, 2);
                    a.packets *= a.mult + 1;
                    const says = rd16(d, 4);
                    a.bytes = if (says != 0) says else @as(u32, a.packet) * a.packets;
                } else a.bytes = @as(u32, a.packet) * a.packets;
            },
            D_CS_INTERFACE => {
                if (!here or alt != 0 or d.len < 4) continue;
                switch (d[2]) {
                    VS_FORMAT_MJPEG => {
                        pixels = .mjpeg;
                        format = d[3];
                        framed = VS_FRAME_MJPEG;
                    },
                    VS_FORMAT_UNCOMPRESSED => {
                        framed = 0;
                        if (d.len < 21) continue;
                        pixels = pixelsOf(d[5..21]);
                        format = d[3];
                        framed = VS_FRAME_UNCOMPRESSED;
                    },
                    VS_FRAME_UNCOMPRESSED, VS_FRAME_MJPEG => if (d[2] == framed) {
                        addMode(c, d, pixels, format);
                    },
                    // (the still image and colour matching descriptors sit
                    // among a format's own; a format of another kind ends it)
                    0x0a, 0x10, 0x12, 0x13, 0x15, 0x16 => framed = 0,
                    else => {},
                }
            },
            else => {},
        }
    }
}

fn addMode(c: *Camera, d: []const u8, pixels: Pixels, format: u8) void {
    if (d.len < 26 or c.nmodes == MAX_MODES) return;
    var m = Mode{ .pixels = pixels, .format = format, .frame = d[3], .w = rd16(d, 5), .h = rd16(d, 7), .max_bytes = rd32(d, 17) };
    if (m.w == 0 or m.h == 0) return;
    const default = rd32(d, 21);
    const kinds = d[25];
    if (kinds == 0) {
        // Any interval from the shortest to the longest, by steps.
        if (d.len < 38) return;
        const low = rd32(d, 26);
        const high = @max(rd32(d, 30), low);
        const step = rd32(d, 34);
        var v = std.math.clamp(WISH, low, high);
        if (step != 0) v = low + (v - low) / step * step;
        m.interval = v;
    } else {
        for (0..kinds) |k| {
            if (26 + k * 4 + 4 > d.len) break;
            const v = rd32(d, 26 + k * 4);
            if (v == 0) continue;
            if (m.interval == 0) {
                m.interval = v;
                continue;
            }
            const slow_enough = v >= WISH_MIN;
            const have = m.interval >= WISH_MIN;
            if (slow_enough and (!have or v < m.interval)) m.interval = v;
            if (!slow_enough and !have and v > m.interval) m.interval = v;
        }
    }
    if (m.interval == 0) m.interval = if (default != 0) default else WISH;
    c.modes[c.nmodes] = m;
    c.nmodes += 1;
}

// ── Which mode ──────────────────────────────────────────────────────────────

pub const Wish = struct {
    w: u32,
    h: u32,
    /// The bytes a second the bus and the driver take at most (an
    /// uncompressed picture may need more than that).
    bytes_per_second: u64 = 24_000_000,
    /// Nothing larger than this.
    max_w: u32 = 1920,
    max_h: u32 = 1080,
    /// The camera's MJPEG could not be read: something else, if it has it.
    no_mjpeg: bool = false,
};

/// The mode to stream for a picture of `wish`'s size. A steady rate comes
/// first, then the size (the same, else the smallest that covers it, else
/// the largest), then MJPEG before uncompressed: it leaves the bus to the
/// disk and the microphone beside it.
pub fn choose(c: *const Camera, wish: Wish) ?Mode {
    var found: ?Mode = null;
    var top: u64 = 0;
    for (c.modeList()) |m| {
        if (!m.pixels.colour() or m.w > wish.max_w or m.h > wish.max_h) continue;
        if (m.w & 1 != 0 or m.h & 1 != 0) continue;
        const need = @as(u64, m.pixels.bytes(m.w, m.h)) * m.fps();
        if (need > wish.bytes_per_second) continue;
        const area = @as(u64, m.w) * m.h;
        const smooth: u64 = if (m.fps() >= 24) 3 else if (m.fps() >= 14) 2 else 1;
        const size: u64 = if (m.w == wish.w and m.h == wish.h)
            0x3000_0000
        else if (m.w >= wish.w and m.h >= wish.h)
            0x2000_0000 - area
        else
            0x1000_0000 + area;
        const kind: u64 = switch (m.pixels) {
            .mjpeg => if (wish.no_mjpeg) 0 else 3,
            .yuy2 => 2,
            else => 1,
        };
        if (wish.no_mjpeg and m.pixels == .mjpeg) continue;
        const s = (smooth << 40) | (size << 4) | kind;
        if (s > top) {
            top = s;
            found = m;
        }
    }
    return found;
}

/// The alternate setting that carries payloads of `payload` bytes (what
/// COMMIT settled on): the smallest that does, else the largest there is.
/// `most`: the bytes a service interval may have at all.
pub fn alternate(c: *const Camera, payload: u32, most: u32) ?Alternate {
    var fits: ?Alternate = null;
    var largest: ?Alternate = null;
    for (c.altList()) |a| {
        if (a.bulk()) return a;
        if (a.bytes > most) continue;
        if (largest == null or a.bytes > largest.?.bytes) largest = a;
        if (a.bytes >= payload and (fits == null or a.bytes < fits.?.bytes)) fits = a;
    }
    return fits orelse largest;
}

// ── PROBE and COMMIT ────────────────────────────────────────────────────────

/// What PROBE and COMMIT carry, the part that matters here.
pub const Probe = struct {
    format: u8,
    frame: u8,
    interval: u32,
    /// The camera's answers: the largest frame, and the largest payload.
    max_frame: u32 = 0,
    payload: u32 = 0,

    /// The bytes to send, `n` of them (Camera.controlBytes).
    pub fn write(p: Probe, out: *[48]u8, n: u8) []const u8 {
        out.* = @splat(0);
        out[0] = 1; // bmHint: keep dwFrameInterval
        out[2] = p.format;
        out[3] = p.frame;
        std.mem.writeInt(u32, out[4..8], p.interval, .little);
        std.mem.writeInt(u32, out[18..22], p.max_frame, .little);
        std.mem.writeInt(u32, out[22..26], p.payload, .little);
        return out[0..n];
    }

    /// The camera's answer; null when it is too short to be one. What it
    /// leaves out or gets wrong is put right as Linux does.
    pub fn read(b: []const u8, m: Mode) ?Probe {
        if (b.len < 26) return null;
        var p = Probe{ .format = b[2], .frame = b[3], .interval = rd32(b, 4), .max_frame = rd32(b, 18), .payload = rd32(b, 22) };
        // (some sign-extend a 16-bit payload size)
        if (p.payload & 0xffff_0000 == 0xffff_0000) p.payload &= 0xffff;
        const whole = m.pixels.bytes(m.w, m.h);
        if (whole != 0) p.max_frame = whole else if (p.max_frame == 0) p.max_frame = m.max_bytes;
        if (p.interval == 0) p.interval = m.interval;
        return p;
    }
};

// ── Payloads into frames ────────────────────────────────────────────────────

const H_FID: u8 = 0x01;
const H_EOF: u8 = 0x02;
const H_ERR: u8 = 0x40;

pub const Counts = struct {
    /// Whole frames, and frames thrown away (a piece missing, the camera's
    /// own error bit, more bytes than fit).
    frames: u32 = 0,
    bad: u32 = 0,
    /// Payloads whose header made no sense.
    headers: u32 = 0,
    /// Payloads the camera marked with an error.
    errors: u32 = 0,
};

/// Puts payloads back together. `sink.done(frame)` is called with each whole
/// frame (the bytes in the current buffer) and gives the next buffer to
/// fill; a frame with a piece missing is not handed on, and its buffer is
/// used again.
pub const Assembler = struct {
    buf: []u8,
    /// An uncompressed frame's exact size; 0: it varies (MJPEG).
    exact: u32 = 0,
    len: usize = 0,
    fid: u8 = 2,
    /// Between the first payload of a frame and its last.
    open: bool = false,
    bad: bool = false,
    counts: Counts = .{},
    /// Bulk: inside a payload that goes on in the next transfer, the bytes
    /// of it so far, and its header's flags.
    in_payload: bool = false,
    payload_len: u32 = 0,
    flags: u8 = 0,
    skip: bool = false,

    /// An isochronous packet: one payload, header and all. An empty one is
    /// an interval with nothing to say.
    pub fn packet(a: *Assembler, p: []const u8, sink: anytype) void {
        if (p.len == 0) return;
        const body = a.header(p, sink) orelse return;
        a.append(body);
        a.footer(sink);
    }

    /// A packet that did not come, or came broken: the frame it belonged to
    /// is not whole. (Between frames it may have been an empty one.)
    pub fn lost(a: *Assembler) void {
        if (a.open) a.bad = true;
        a.in_payload = false;
    }

    /// A bulk transfer of `p`, of `asked` bytes at most. A payload may take
    /// several: it ends with a transfer that came short, or when it has
    /// `payload` bytes (dwMaxPayloadTransferSize).
    pub fn chunk(a: *Assembler, p: []const u8, asked: u32, payload: u32, sink: anytype) void {
        var body = p;
        if (!a.in_payload) {
            // (a transfer of nothing ends a payload that filled its last)
            if (p.len == 0) return;
            a.payload_len = 0;
            a.skip = false;
            a.in_payload = true;
            body = a.header(p, sink) orelse blk: {
                a.skip = true;
                break :blk p[0..0];
            };
        }
        a.payload_len += @intCast(p.len);
        if (!a.skip) a.append(body);
        if (p.len < asked or a.payload_len >= payload) {
            a.in_payload = false;
            if (!a.skip) a.footer(sink);
        }
    }

    /// The payload's header read: what follows it, or null when the payload
    /// is to be passed over.
    fn header(a: *Assembler, p: []const u8, sink: anytype) ?[]const u8 {
        if (p.len < 2 or p[0] < 2 or p[0] > p.len) {
            a.counts.headers += 1;
            if (a.open) a.bad = true;
            return null;
        }
        const body = p[p[0]..];
        a.flags = p[1];
        const fid = a.flags & H_FID;
        if (a.open and fid != a.fid) {
            // The next frame has begun: the last one's end was not marked
            // (or was in a packet that got lost).
            a.finish(sink);
        } else if (!a.open and fid == a.fid) {
            // After a frame's end its FID comes on for the empty payloads
            // of the pause. (A camera whose FID never changes: an MJPEG
            // frame shows where it starts.)
            if (a.exact != 0 or body.len < 2 or body[0] != 0xff or body[1] != 0xd8) return null;
        }
        if (!a.open) {
            a.open = true;
            a.bad = false;
            a.len = 0;
            a.fid = fid;
        }
        if (a.flags & H_ERR != 0) {
            a.counts.errors += 1;
            a.bad = true;
        }
        return body;
    }

    fn append(a: *Assembler, body: []const u8) void {
        if (body.len > a.buf.len - a.len) {
            a.bad = true;
            return;
        }
        @memcpy(a.buf[a.len..][0..body.len], body);
        a.len += body.len;
    }

    fn footer(a: *Assembler, sink: anytype) void {
        // (an end with nothing before it: a camera's odd extra payload)
        if (a.flags & H_EOF != 0 and a.len > 0) a.finish(sink);
    }

    fn finish(a: *Assembler, sink: anytype) void {
        a.open = false;
        const whole = !a.bad and a.len > 0 and if (a.exact != 0)
            a.len == a.exact
        else
            a.len > 4 and a.buf[0] == 0xff and a.buf[1] == 0xd8;
        if (whole) {
            a.counts.frames += 1;
            a.buf = sink.done(a.buf[0..a.len]);
        } else a.counts.bad += 1;
        a.len = 0;
        a.bad = false;
    }
};

// ── Uncompressed pictures into YUYV ─────────────────────────────────────────

/// A frame of `m` (not MJPEG) as YUYV, into `out`; false when either is too
/// small.
pub fn toYuyv(m: Mode, in: []const u8, out: []u8) bool {
    const w: usize = m.w;
    const h: usize = m.h;
    const need = m.pixels.bytes(m.w, m.h);
    if (need == 0 or w & 1 != 0 or h & 1 != 0 or in.len < need or out.len < w * h * 2) return false;
    switch (m.pixels) {
        .yuy2 => @memcpy(out[0 .. w * h * 2], in[0 .. w * h * 2]),
        .uyvy => {
            var i: usize = 0;
            while (i < w * h * 2) : (i += 2) {
                out[i] = in[i + 1];
                out[i + 1] = in[i];
            }
        },
        .nv12, .i420 => for (0..h) |y| {
            const luma = in[y * w ..][0..w];
            const row = out[y * w * 2 ..][0 .. w * 2];
            const c = w * h;
            for (0..w / 2) |x| {
                row[x * 4] = luma[x * 2];
                row[x * 4 + 2] = luma[x * 2 + 1];
                if (m.pixels == .nv12) {
                    row[x * 4 + 1] = in[c + (y / 2) * w + x * 2];
                    row[x * 4 + 3] = in[c + (y / 2) * w + x * 2 + 1];
                } else {
                    row[x * 4 + 1] = in[c + (y / 2) * (w / 2) + x];
                    row[x * 4 + 3] = in[c + c / 4 + (y / 2) * (w / 2) + x];
                }
            }
        },
        .grey => for (0..w * h) |i| {
            out[i * 2] = in[i];
            out[i * 2 + 1] = 128;
        },
        .mjpeg, .other => return false,
    }
    return true;
}

/// A YUYV picture of `sw` x `sh` (even sizes) made `dw` x `dh`: its middle
/// in the shape asked for, each pixel the mean of the four around it.
pub fn scale(in: []const u8, sw: u32, sh: u32, out: []u8, dw: u32, dh: u32) bool {
    if (sw < 2 or sh < 2 or dw < 2 or dh < 2 or (sw | sh | dw | dh) & 1 != 0) return false;
    if (in.len < @as(usize, sw) * sh * 2 or out.len < @as(usize, dw) * dh * 2) return false;
    // The part of the picture that has the shape of the new one.
    var cw = sw;
    var ch = sh;
    if (@as(u64, sw) * dh > @as(u64, sh) * dw) cw = @max(@as(u32, @intCast(@as(u64, sh) * dw / dh)) & ~@as(u32, 1), 2) else ch = @max(@as(u32, @intCast(@as(u64, sw) * dh / dw)) & ~@as(u32, 1), 2);
    const x0 = ((sw - cw) / 2) & ~@as(u32, 1);
    const y0 = (sh - ch) / 2;
    const stride = @as(usize, sw) * 2;
    // (16.16 steps; the last column and row stay inside)
    const step_x = (@as(u64, cw) << 16) / dw;
    const step_y = (@as(u64, ch) << 16) / dh;
    for (0..dh) |y| {
        const fy = y * step_y + step_y / 2 -| 0x8000;
        const sy: usize = @intCast(@min(fy >> 16, ch - 1));
        const wy: u32 = @intCast((fy >> 8) & 0xff);
        const up = in[(y0 + sy) * stride ..][0..stride];
        const down = in[(y0 + @min(sy + 1, ch - 1)) * stride ..][0..stride];
        const row = out[y * dw * 2 ..][0 .. dw * 2];
        for (0..dw) |x| {
            const fx = x * step_x + step_x / 2 -| 0x8000;
            const sx: usize = @intCast(@min(fx >> 16, cw - 1));
            const wx: u32 = @intCast((fx >> 8) & 0xff);
            const a = (x0 + sx) * 2;
            const b = (x0 + @min(sx + 1, cw - 1)) * 2;
            row[x * 2] = mix(up[a], up[b], down[a], down[b], wx, wy);
            if (x & 1 != 0) continue;
            // The pair's colours: from the pair they fall in.
            const p = a & ~@as(usize, 3);
            row[x * 2 + 1] = mix(up[p + 1], up[p + 1], down[p + 1], down[p + 1], 0, wy);
            row[x * 2 + 3] = mix(up[p + 3], up[p + 3], down[p + 3], down[p + 3], 0, wy);
        }
    }
    return true;
}

inline fn mix(a: u32, b: u32, c: u32, d: u32, wx: u32, wy: u32) u8 {
    const top = a * (256 - wx) + b * wx;
    const low = c * (256 - wx) + d * wx;
    return @truncate((top * (256 - wy) + low * wy + 0x8000) >> 16);
}

test {
    _ = @import("uvc_test.sig");
}
