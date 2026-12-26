//! Intel Wi-Fi 6 AX201: the MAC built into Ice, Comet and Tiger Lake chipsets
//! ("22000" family, gen2 transport) with firmware interface 77.
//!
//! Register order, DMA layouts and command versions were checked against
//! OpenBSD iwx(4) (ISC) and Linux iwlwifi v6.12. The device is polled: no
//! interrupt is ever delivered. All memory is the caller's (`Memory`).
//!
//! `Device(Io)` owns the transport and the firmware commands. The caller owns
//! the station: what to join, the 802.11 frames and the WPA2 handshake.
//! 20 MHz legacy rates (up to 54 Mbit/s) on 2.4 and 5 GHz; CCMP in hardware.
const std = @import("std");

fn put16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .little);
}
fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}
fn put64(b: []u8, at: usize, v: u64) void {
    std.mem.writeInt(u64, b[at..][0..8], v, .little);
}
fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

// ── Which chip, and which firmware ──────────────────────────────────────────

/// How the platform's crystal settles, by PCI device.
pub const Platform = struct { ltr_delay: u32, low_latency_crystal: bool, crystal_us: u32 };

pub fn platform(device: u16) ?Platform {
    return switch (device) {
        0x02f0, 0x06f0 => .{ .ltr_delay = 1, .low_latency_crystal = false, .crystal_us = 500 },
        0x34f0, 0x3df0, 0x4df0 => .{ .ltr_delay = 3, .low_latency_crystal = false, .crystal_us = 1820 },
        0x43f0, 0xa0f0 => .{ .ltr_delay = 2, .low_latency_crystal = true, .crystal_us = 12000 },
        else => null,
    };
}

/// CSR_HW_REV as the firmware names use it: the step from bits 0-1 in bits 2-3.
pub fn normalizeRevision(raw: u32) u32 {
    return (raw & 0xfff0) | ((raw & 3) << 2);
}

pub fn firmwarePath(revision: u32) []const u8 {
    return switch (revision) {
        0x338 => "lib/firmware/iwlwifi-Qu-c0-hr-b0-77.ucode",
        0x354 => "lib/firmware/iwlwifi-QuZ-a0-hr-b0-77.ucode",
        else => "lib/firmware/iwlwifi-Qu-b0-hr-b0-77.ucode",
    };
}

/// The chipset's MAC can be paired with the older 9000-series radio, which
/// needs another firmware.
pub fn olderRadio(rf_id: u32) bool {
    const kind = (rf_id >> 12) & 0xfff;
    return kind == 0x105 or kind == 0x108;
}

// ── The firmware file ───────────────────────────────────────────────────────

pub const FirmwareError = error{ BadFirmware, UnsupportedFirmware };

pub const Firmware = struct {
    pub const max_sections = 128;
    sections: [max_sections][]const u8 = undefined,
    lmac: usize = 0,
    umac: usize = 0,
    paging: usize = 0,
    phy: u32 = 0,
    api: [4]u32 = @splat(0),
    capa: [4]u32 = @splat(0),
    versions: []const u8 = &.{},

    pub fn parse(self: *Firmware, file: []const u8) FirmwareError!void {
        self.* = .{};
        if (file.len < 88 or get32(file, 0) != 0 or get32(file, 4) != 0x0a4c5749) return error.BadFirmware;
        var at: usize = 88;
        var part: u2 = 0;
        while (at + 8 <= file.len) {
            const kind = get32(file, at);
            const len: usize = get32(file, at + 4);
            at += 8;
            if (len > file.len - at) return error.BadFirmware;
            const body = file[at..][0..len];
            at += @min(std.mem.alignForward(usize, len, 4), file.len - at);
            switch (kind) {
                19 => {
                    if (len < 4) return error.BadFirmware;
                    switch (get32(body, 0)) {
                        0xffffcccc => if (part == 0) {
                            part = 1;
                        } else return error.BadFirmware,
                        0xaaaabbbb => if (part == 1) {
                            part = 2;
                        } else return error.BadFirmware,
                        else => {
                            const n = self.count();
                            const own = switch (part) {
                                0 => &self.lmac,
                                1 => &self.umac,
                                else => &self.paging,
                            };
                            if (n == max_sections or own.* == 64) return error.BadFirmware;
                            self.sections[n] = body[4..];
                            own.* += 1;
                        },
                    }
                },
                23 => if (len == 4) {
                    self.phy = get32(body, 0);
                },
                29, 30 => if (len == 8 and get32(body, 0) < 4) {
                    const words = if (kind == 29) &self.api else &self.capa;
                    words[get32(body, 0)] |= get32(body, 4);
                },
                48 => self.versions = body[0 .. len & ~@as(usize, 3)],
                else => {},
            }
        }
        if (self.lmac == 0 or self.umac == 0 or self.paging == 0) return error.BadFirmware;
        for (expected) |e| if (self.version(e[0], e[1])[e[2]] != e[3]) return error.UnsupportedFirmware;
    }

    pub fn count(self: *const Firmware) usize {
        return self.lmac + self.umac + self.paging;
    }
    /// Command and notification version (99: not listed).
    pub fn version(self: *const Firmware, group: u8, op: u8) [2]u8 {
        var v = self.versions;
        while (v.len >= 4) : (v = v[4..]) if (v[0] == op and v[1] == group) return .{ v[2], v[3] };
        return .{ 99, 99 };
    }
    pub fn hasApi(self: *const Firmware, bit: u7) bool {
        return self.api[bit >> 5] >> @as(u5, @truncate(bit)) & 1 != 0;
    }
    pub fn hasCapa(self: *const Firmware, bit: u7) bool {
        return self.capa[bit >> 5] >> @as(u5, @truncate(bit)) & 1 != 0;
    }
    pub fn txAntennas(self: *const Firmware) u32 {
        return (self.phy >> 16) & 15;
    }
    pub fn rxAntennas(self: *const Firmware) u32 {
        return (self.phy >> 20) & 15;
    }
    pub fn pages(self: *const Firmware) usize {
        var n: usize = 0;
        for (self.sections[0..self.count()]) |s| n += (s.len + 4095) / 4096;
        return n;
    }

    // Group, command, 0 for the command or 1 for its answer, version: every
    // layout below that changed between firmware releases.
    const expected = [_][4]u8{
        .{ 0, 0x01, 1, 6 }, .{ 1, 0x08, 0, 4 }, .{ 1, 0x0d, 0, 15 }, .{ 1, 0x18, 0, 12 },
        .{ 1, 0x1c, 0, 9 }, .{ 1, 0x1c, 1, 7 }, .{ 1, 0x28, 0, 5 },  .{ 1, 0x2b, 0, 2 },
        .{ 1, 0xc8, 1, 5 }, .{ 2, 0x01, 0, 2 }, .{ 3, 0x05, 0, 1 },  .{ 5, 0x08, 0, 2 },
        .{ 5, 0x0f, 0, 4 }, .{ 5, 0x17, 0, 3 }, .{ 5, 0x18, 0, 1 },
    };
};

// ── Channels ────────────────────────────────────────────────────────────────

/// The order of the firmware's channel tables; 0-13 are 2.4 GHz.
pub const channel_order = [_]u8{
    1,   2,   3,   4,   5,   6,   7,   8,   9,   10,  11,  12,  13,  14,
    36,  40,  44,  48,  52,  56,  60,  64,  68,  72,  76,  80,  84,  88,
    92,  96,  100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 144,
    149, 153, 157, 161, 165, 169, 173, 177, 181,
};

pub fn is5GHz(channel: u8) bool {
    return channel > 14;
}

// ── Commands (payloads zeroed by the caller) ────────────────────────────────

pub const scan_size = 1940;

/// One pass over `channels`, listening for a beacon interval on each. (An
/// active scan would have to name the networks to probe for.)
pub fn scanCommand(b: *[scan_size]u8, channels: []const u8, mac: [6]u8) void {
    put32(b, 4, 6); // priority
    put16(b, 8, 0x0886); // every network, iteration notices, adaptive dwell, listen only
    b[12] = 10; // active dwell on each radio, ms
    b[13] = 10;
    b[14] = 2;
    b[15] = 8;
    b[16] = 10;
    put16(b, 18, 300);
    put32(b, 36, 6);
    b[40] = 110; // passive dwell
    b[41] = 110;
    const n = @min(channels.len, 67);
    b[44] = 0x20;
    b[45] = @intCast(n);
    b[46] = 10;
    b[47] = 2;
    for (channels[0..n], 0..) |ch, i| {
        const c = b[48 + 8 * i ..][0..8];
        c[4] = ch;
        c[5] = band(ch);
        c[6] = 1;
    }
    b[586] = 1; // one iteration
    // The probe request: header and empty SSID, then each band's rates.
    const frame = b[616..1128];
    frame[0] = 0x40;
    @memset(frame[4..10], 0xff);
    frame[10..16].* = mac;
    @memset(frame[16..22], 0xff);
    @memcpy(frame[26..][0..rates_24.len], &rates_24);
    const ds = 26 + rates_24.len;
    frame[ds..][0..3].* = .{ 3, 1, 0 }; // (the firmware fills in the channel)
    const five = ds + 3;
    @memcpy(frame[five..][0..rates_5.len], &rates_5);
    put16(b, 598, 26);
    put16(b, 600, 26);
    put16(b, 602, rates_24.len + 3);
    put16(b, 604, five);
    put16(b, 606, rates_5.len);
    put16(b, 612, five + rates_5.len);
}

pub const rates_24 = [_]u8{ 1, 8, 0x82, 0x84, 0x8b, 0x96, 12, 18, 24, 36, 50, 4, 48, 72, 96, 108 };
pub const rates_5 = [_]u8{ 1, 8, 0x8c, 18, 0x98, 36, 0xb0, 72, 96, 108 };

fn band(channel: u8) u8 {
    return if (is5GHz(channel)) 0 else 1;
}

pub const Action = enum(u32) { add = 1, modify = 2, remove = 3 };

pub fn phyCommand(b: *[32]u8, action: Action, channel: u8) void {
    put32(b, 4, @backingInt(action));
    put32(b, 8, channel);
    b[12] = band(channel);
}

/// `streams`: how many at once may come (1 without 802.11n).
pub fn receiveChainCommand(b: *[32]u8, antennas: u32, streams: u32) void {
    put32(b, 4, antennas << 1 | streams << 10 | streams << 12);
}

/// What the access point's beacons say about their own timing: needed to
/// tell the firmware when to expect the next one.
pub const Timing = struct { tsf: u64 = 0, heard_at: u32 = 0, interval: u16 = 100, dtim_count: u8 = 0, dtim_period: u8 = 0 };

/// What an access point says about 802.11n ("HT"), at 20 MHz.
pub const Ht = struct {
    capability: u16 = 0,
    /// Largest aggregate (bits 0-1) and the gap between its frames (2-4).
    ampdu: u8 = 0,
    /// MCS 0-7, and 8-15 on two streams.
    mcs: [2]u8 = .{ 0, 0 },
    /// Others here do not hear 802.11n: announce each frame to them.
    protect: bool = false,
};

/// One access category's turn at the air.
pub const Turn = struct { min: u16, max: u16, aifs: u8, txop: u16 };
/// Best effort, background, video, voice: what 802.11 says without word
/// from the access point (`txop` in µs).
pub const default_turns = [4]Turn{
    .{ .min = 15, .max = 1023, .aifs = 3, .txop = 0 },
    .{ .min = 15, .max = 1023, .aifs = 7, .txop = 0 },
    .{ .min = 7, .max = 15, .aifs = 2, .txop = 3008 },
    .{ .min = 3, .max = 7, .aifs = 2, .txop = 1504 },
};

pub const Link = struct {
    mac: [6]u8,
    bssid: [6]u8,
    channel: u8,
    /// Supported rates as the beacon lists them (500 kbit/s, 0x80: basic).
    rates: []const u8,
    short_preamble: bool = false,
    short_slot: bool = false,
    protect: bool = false,
    timing: Timing = .{},
    aid: u16 = 0,
    /// Null: without 802.11n.
    ht: ?Ht = null,
    /// Frames carry a traffic class (WMM), and have a queue for it.
    wmm: bool = false,
    turns: [4]Turn = default_turns,
};

/// Bit per rate in the firmware's order: 1, 2, 5.5, 11, then 6 to 54 Mbit/s.
pub fn rateBits(rates: []const u8, basic_only: bool) u16 {
    const order = [_]u8{ 2, 4, 11, 22, 12, 18, 24, 36, 48, 72, 96, 108 };
    var bits: u16 = 0;
    for (rates) |r| {
        if (basic_only and r & 0x80 == 0) continue;
        for (order, 0..) |v, i| if (r & 0x7f == v) {
            bits |= @as(u16, 1) << @intCast(i);
        };
    }
    return bits;
}

/// The rates answers may use: every mandatory rate up to the basic ones.
fn ackRates(link: Link) struct { cck: u32, ofdm: u32 } {
    const basic = rateBits(link.rates, true);
    var cck: u32 = basic & 15;
    if (cck == 0) cck = 15;
    cck |= (@as(u32, 1) << @intCast(@as(u6, 32 - @clz(cck)))) - 1;
    const ofdm = basic >> 4;
    var out: u32 = ofdm | 1;
    const highest: u32 = if (ofdm == 0) 0x10 else ofdm;
    if (highest >= 0x04) out |= 0x04;
    if (highest >= 0x10) out |= 0x10;
    return .{ .cck = if (is5GHz(link.channel)) 0 else cck, .ofdm = out };
}

pub fn macCommand(b: *[148]u8, action: Action, link: Link) void {
    put32(b, 4, @backingInt(action));
    if (action == .remove) return;
    put32(b, 8, 5); // a station
    b[16..22].* = link.mac;
    b[24..30].* = link.bssid;
    const acks = ackRates(link);
    put32(b, 32, acks.cck);
    put32(b, 36, acks.ofdm);
    const mixed = if (link.ht) |ht| ht.protect else false;
    put32(b, 40, @as(u32, if (link.protect) 8 else 0) | @as(u32, if (mixed) 1 << 23 | 1 << 24 else 0));
    put32(b, 44, if (link.short_preamble) 0x20 else 0);
    put32(b, 48, if (link.short_slot or is5GHz(link.channel)) 0x10 else 0);
    if (link.aid != 0) put32(b, 56, @as(u32, if (link.wmm) 1 else 0) | @as(u32, if (link.ht != null) 2 else 0));
    // (the firmware's order: background, best effort, video, voice)
    for ([_]u3{ 2, 1, 3, 4 }, link.turns) |fifo, q| {
        const at = 60 + 8 * @as(usize, fifo);
        put16(b, at, q.min);
        put16(b, at + 2, q.max);
        b[at + 4] = q.aifs;
        b[at + 5] = @as(u8, 1) << fifo;
        put16(b, at + 6, q.txop);
    }
    const t = link.timing;
    // Beacons keep coming to the host until their timing is known.
    const settled = action == .modify and link.aid != 0 and t.dtim_period != 0;
    put32(b, 52, if (settled) 0x04 else 0x44);
    if (settled) {
        const offset = @as(u32, t.dtim_count) * t.interval * 1024;
        put32(b, 100, 1);
        put32(b, 104, t.heard_at +% offset);
        put64(b, 108, t.tsf +% offset);
        put32(b, 140, t.heard_at);
    }
    put32(b, 116, t.interval);
    put32(b, 124, @as(u32, t.interval) * t.dtim_period);
    put32(b, 132, 10);
    put32(b, 136, link.aid);
}

pub fn bindingCommand(b: *[28]u8, action: Action) void {
    put32(b, 4, @backingInt(action));
    put32(b, 12, 0xffffffff);
    put32(b, 16, 0xffffffff);
}

/// The access point's record; what it can do is said once it accepted us.
pub fn stationCommand(b: *[48]u8, modify: bool, link: Link, antennas: u32) void {
    b[0] = @intFromBool(modify);
    if (!modify) {
        b[8..14].* = link.bssid;
    }
    // No aggregates until agreed, in any class: said with every change, as
    // Linux does.
    put16(b, 2, 0xffff);
    var flags: u32 = 0;
    var mask: u32 = 0x3c000000; // channel width, streams
    if (modify) if (link.ht) |ht| {
        mask |= 0xf << 19 | 7 << 23;
        flags = @as(u32, ht.ampdu & 3) << 19 | @as(u32, ht.ampdu >> 2 & 7) << 23;
        if (antennas > 1 and ht.mcs[1] != 0) flags |= 1 << 28;
    };
    put32(b, 20, flags);
    put32(b, 24, mask);
}

pub fn drainCommand(b: *[48]u8, drain: bool) void {
    b[0] = 1;
    put32(b, 20, if (drain) 1 << 12 else 0);
    put32(b, 24, 1 << 12);
}

/// What the firmware may choose from for each frame.
pub fn rateCommand(b: *[28]u8, link: Link, antennas: u32) void {
    b[6] = 1; // one antenna for legacy rates
    put16(b, 10, rateBits(link.rates, false));
    put16(b, 24, 2346);
    const ht = link.ht orelse return;
    b[5] = 1;
    b[6] = @truncate(antennas & 3);
    b[7] = @intFromBool(ht.capability & 0x20 != 0); // the short guard interval
    put16(b, 12, ht.mcs[0]);
    if (@popCount(antennas & 3) > 1) put16(b, 18, ht.mcs[1]);
    put16(b, 24, 3839);
}

pub fn keyCommand(b: *[80]u8, action: Action, id: u8, group: bool, key: [16]u8) void {
    put32(b, 0, @backingInt(action));
    put32(b, 4, 1);
    put32(b, 8, id);
    put32(b, 12, if (group) 0x42 else 0x02);
    if (action != .remove) b[16..32].* = key;
}

/// How long received frames may gather before they are handed over: `on`
/// with an access point, the defaults without.
pub fn fifoCommand(b: *[92]u8, on: bool) void {
    put32(b, 0, if (on) 1 else 3);
    put32(b, 4, 4096);
    put32(b, 8, if (on) 4096 else 8192);
    for (0..10) |i| put32(b, 12 + 4 * i, 1000000);
    const timers = [_]u32{ 2016, 320, 2016, 320, 10016, 2016, 2016, 320, 2016, 320 };
    for (timers, 0..) |v, i| put32(b, 52 + 4 * i, if (on) v else if (i & 1 == 0) 400 else 160);
}

/// The table the chip loads its firmware from.
pub const Rings = struct { free: u64, used: u64, status: u64, commands: u64 };

pub fn contextInfo(b: *[1792]u8, revision: u16, rings: Rings) void {
    put16(b, 0, revision);
    put16(b, 4, 1792 / 4);
    put32(b, 8, 0x100 | 9 << 4 | 4 << 9); // long descriptors, 512 receive buffers of 4 KiB
    put64(b, 24, rings.free);
    put64(b, 32, rings.used);
    put64(b, 40, rings.status);
    put64(b, 48, rings.commands);
    b[56] = 5; // 256 commands
}

// ── Packets from the chip ───────────────────────────────────────────────────

pub const Packet = struct {
    op: u8,
    group: u8,
    failed: bool,
    index: u8,
    queue: u8,
    /// Sent by the firmware on its own, not an answer.
    notice: bool,
    data: []const u8,
};

/// The packets of one receive buffer (each starts on 64 bytes).
pub const Packets = struct {
    buffer: []const u8,
    at: usize = 0,

    pub fn next(self: *Packets) ?Packet {
        if (self.at + 8 > self.buffer.len) return null;
        const b = self.buffer[self.at..];
        const head = get32(b, 0);
        if (head == 0x55550000 or (b[4] == 0 and b[6] == 0 and b[7] & 0x7f == 0)) return null;
        const len = 4 + @as(usize, head & 0x3fff);
        if (len < 8 or len > b.len) return null;
        self.at += std.mem.alignForward(usize, len, 64);
        return .{
            .op = b[4],
            .group = b[5] & 0x0f,
            .failed = b[5] & 0x40 != 0,
            .index = b[6],
            .queue = b[7] & 0x7f,
            .notice = b[7] & 0x80 != 0,
            .data = b[8..len],
        };
    }
};

pub const Mpdu = struct {
    header: []const u8,
    body: []const u8,
    rssi: i32,
    channel: u8,
    /// The chip's clock when the frame arrived (1 µs).
    heard_at: u32,
    encrypted: bool,
    /// The CCMP packet number of a decrypted frame.
    pn: u48 = 0,
    /// Which key opened it (packet numbers count per key).
    key_id: u2 = 0,
    /// The chip took several frames sent as one apart: which this is (they
    /// share a packet number). Null: it came alone.
    part: ?u7 = null,

    pub fn parse(d: []const u8) ?Mpdu {
        if (d.len < 48) return null;
        const status = get32(d, 12);
        if (status & 3 != 3) return null; // checksum, overrun
        const len: usize = get16(d, 0);
        if (len < 24 or len > d.len - 48) return null;
        const f = d[48..][0..len];
        var hl: usize = 24;
        if (f[0] & 0x0c == 8) {
            if (f[1] & 3 == 3) hl += 6;
            if (f[0] & 0x80 != 0) hl += if (f[1] & 0x80 != 0) 6 else 2;
        }
        if (len < hl) return null;
        const pad: usize = if (d[3] & 0x20 != 0) 2 else 0;
        const strongest = @min(if (d[32] == 0) 255 else d[32], if (d[33] == 0) 255 else d[33]);
        var m = Mpdu{
            .header = f[0..hl],
            .body = undefined,
            .rssi = -@as(i32, strongest),
            .channel = d[34],
            .heard_at = get32(d, 36),
            .encrypted = f[1] & 0x40 != 0,
            .part = if (d[3] & 0x40 != 0) @truncate(d[4]) else null,
        };
        var start = hl;
        var end = len;
        if (m.encrypted) {
            // CCMP, decrypted, and its integrity check passed.
            if (status & 0x700 != 0x200 or status & 0x840 != 0x840 or len < hl + 8) return null;
            const iv = f[hl..][0..8];
            if (iv[3] & 0x20 == 0) return null;
            m.pn = @as(u48, std.mem.readInt(u32, iv[4..8], .little)) << 16 | std.mem.readInt(u16, iv[0..2], .little);
            m.key_id = @truncate(iv[3] >> 6);
            start += 8;
        }
        start += pad;
        if (start > end) end = start;
        if (end > len) return null;
        m.body = f[start..end];
        return m;
    }
};

// ── Beacons ─────────────────────────────────────────────────────────────────

pub const Security = enum { open, wpa2, unsupported };

pub const Bss = struct {
    bssid: [6]u8,
    channel: u8,
    rssi: i32,
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,
    capability: u16,
    protect: bool = false,
    rates: [16]u8 = undefined,
    rates_len: u8 = 0,
    security: Security = .open,
    /// The whole RSN element, for the handshake's downgrade check.
    rsn: [255]u8 = undefined,
    rsn_len: u8 = 0,
    group_cipher: u8 = 4,
    timing: Timing = .{},
    ht: ?Ht = null,
    wmm: bool = false,
    turns: [4]Turn = default_turns,

    pub fn rsnElement(self: *const Bss) []const u8 {
        return self.rsn[0..self.rsn_len];
    }

    pub fn ssid(self: *const Bss) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn link(self: *const Bss, mac: [6]u8, aid: u16) Link {
        return .{
            .mac = mac,
            .bssid = self.bssid,
            .channel = self.channel,
            .rates = self.rates[0..self.rates_len],
            .short_preamble = self.capability & 0x20 != 0,
            .short_slot = self.capability & 0x400 != 0,
            .protect = self.protect,
            .timing = self.timing,
            .aid = aid,
            .ht = if (self.wmm) self.ht else null, // (802.11n needs WMM)
            .wmm = self.wmm,
            .turns = self.turns,
        };
    }

    /// The elements that say what an access point can do, from a beacon or
    /// its answer to an association.
    pub fn ability(self: *Bss, id: u8, v: []const u8) void {
        switch (id) {
            45 => if (v.len >= 26) {
                const protect = if (self.ht) |h| h.protect else false;
                self.ht = .{ .capability = get16(v, 0), .ampdu = v[2], .mcs = v[3..5].*, .protect = protect };
            },
            61 => if (v.len >= 3) if (self.ht) |*h| {
                h.protect = v[2] & 1 != 0;
            },
            221 => if (v.len >= 7 and std.mem.eql(u8, v[0..5], &.{ 0x00, 0x50, 0xf2, 2, v[4] }) and v[4] <= 1) {
                self.wmm = true;
                if (v[4] != 1 or v.len < 24) return;
                for (0..4) |i| {
                    const r = v[8 + 4 * i ..][0..4];
                    self.turns[r[0] >> 5 & 3] = .{
                        .min = @intCast((@as(u32, 1) << @as(u4, @truncate(r[1]))) - 1),
                        .max = @intCast((@as(u32, 1) << @as(u4, @truncate(r[1] >> 4))) - 1),
                        .aifs = @max(r[0] & 15, 2),
                        .txop = get16(r, 2) *| 32,
                    };
                }
            },
            else => {},
        }
    }

    /// A beacon or probe response with a name; null for anything else.
    pub fn parse(m: Mpdu) ?Bss {
        const h = m.header;
        if ((h[0] != 0x80 and h[0] != 0x50) or m.encrypted or m.body.len < 12 or h[16] & 1 != 0) return null;
        var e = Bss{ .bssid = h[16..22].*, .channel = m.channel, .rssi = m.rssi, .capability = get16(m.body, 10) };
        e.timing = .{ .tsf = std.mem.readInt(u64, m.body[0..8], .little), .heard_at = m.heard_at, .interval = get16(m.body, 8) };
        if (e.timing.interval == 0) e.timing.interval = 100;
        var rest = m.body[12..];
        while (rest.len >= 2 and rest[1] <= rest.len - 2) {
            const len: usize = rest[1];
            const v = rest[2..][0..len];
            switch (rest[0]) {
                0 => {
                    if (len > 32) return null;
                    @memcpy(e.name[0..len], v);
                    e.name_len = @intCast(len);
                },
                1, 50 => for (v) |r| if (e.rates_len < e.rates.len) {
                    e.rates[e.rates_len] = r;
                    e.rates_len += 1;
                },
                // A strong neighbour is heard on the next channels too.
                3 => if (len == 1 and !is5GHz(m.channel)) {
                    e.channel = v[0];
                },
                5 => if (len >= 2) {
                    e.timing.dtim_count = v[0];
                    e.timing.dtim_period = @max(v[1], 1);
                },
                42 => if (len >= 1) {
                    e.protect = v[0] & 2 != 0;
                },
                61 => if (len >= 1) {
                    e.channel = v[0];
                },
                48 => if (len + 2 > e.rsn.len) {
                    e.security = .unsupported;
                } else {
                    @memcpy(e.rsn[0 .. len + 2], rest[0 .. len + 2]);
                    e.rsn_len = @intCast(len + 2);
                    e.security = classify(v, &e.group_cipher);
                },
                else => {},
            }
            e.ability(rest[0], v);
            rest = rest[2 + len ..];
        }
        if (e.name_len == 0 or e.name[0] == 0 or std.mem.indexOfScalar(u8, &channel_order, e.channel) == null) return null;
        if (e.rsn_len == 0 and e.security == .open and e.capability & 0x10 != 0) e.security = .unsupported; // WEP, WPA1
        return e;
    }

    /// WPA2-Personal with CCMP throughout, without mandatory protected
    /// management frames, is what this driver joins.
    fn classify(v: []const u8, group: *u8) Security {
        if (v.len < 8 or get16(v, 0) != 1 or !std.mem.eql(u8, v[2..5], &.{ 0, 15, 172 })) return .unsupported;
        group.* = v[5];
        var rest = v[6..];
        if (!has(&rest, 4) or !has(&rest, 2) or group.* != 4) return .unsupported;
        if (rest.len >= 2 and rest[0] & 0x40 != 0) return .unsupported;
        return .wpa2;
    }
    fn has(rest: *[]const u8, want: u8) bool {
        if (rest.len < 2) return false;
        const n: usize = get16(rest.*, 0);
        if (n == 0 or n > (rest.len - 2) / 4) return false;
        var found = false;
        for (0..n) |i| {
            if (std.mem.eql(u8, rest.*[2 + 4 * i ..][0..4], &.{ 0, 15, 172, want })) found = true;
        }
        rest.* = rest.*[2 + 4 * n ..];
        return found;
    }
};

// ── The device ──────────────────────────────────────────────────────────────

const csr = struct {
    const config = 0x000;
    const coalescing = 0x004;
    const int = 0x008;
    const int_mask = 0x00c;
    const fh_int = 0x010;
    const reset = 0x020;
    const control = 0x024;
    const revision = 0x028;
    const gio = 0x03c;
    const context = 0x040;
    const gp1_clear = 0x05c;
    const mailbox_set = 0x088;
    const rf_id = 0x09c;
    const shadow = 0x0a8;
    const gio_chicken = 0x100;
    const hpet = 0x240;
    const link_power = 0x250;
    const mac_otp = 0x380;
    const mac_strap = 0x388;
    const mem_read_addr = 0x40c;
    const mem_read = 0x41c;
    const prph_write_addr = 0x444;
    const prph_read_addr = 0x448;
    const prph_write = 0x44c;
    const prph_read = 0x450;
    const write_pointer = 0x460;
    const rx_write_pointer = 0x1c80;
};
const prph = struct {
    const hpm_debug = 0xa03440;
    const hipm = 0xa03458;
    const umac_ltr = 0xa03480;
    const mac_ltr = 0xa0348c;
    const write_protect = 0xa04d00;
    const chicken = 0xa05c00;
    const cpu_run = 0xa05c44;
    const rx_status = 0xa09808;
    const rx_dma = 0xa09820;
};

pub const Error = FirmwareError || error{
    NoDevice,
    CardNotReady,
    PersistenceLocked,
    ClockTimeout,
    AccessTimeout,
    RadioOff,
    AliveTimeout,
    FirmwareFault,
    CommandTimeout,
    CommandRefused,
    BadAnswer,
    NoAddress,
    TooLong,
};

pub const Memory = struct {
    /// `ring_pages` and `firmware_pages` contiguous 4 KiB pages below 4 GiB,
    /// addressed alike by the CPU and the device.
    rings: u64,
    firmware: u64,
    pub const ring_pages = 948;
    pub const firmware_pages = 480;
};

/// Io: read32, write32, write8, nowUs, delay, barrier; and mpdu(Mpdu) for
/// each frame heard while the device is polled. `mpdu` may `send`, but must
/// not call anything that waits for the firmware.
pub fn Device(comptime Io: type) type {
    return struct {
        const Self = @This();
        const ring = 256;
        const rx_count = 512;
        const at_context = 0;
        const at_free = 1 << 12;
        const at_used = 2 << 12;
        const at_status = at_used + 2048;
        const at_bytes = 3 << 12;
        const at_cmd_tfd = 4 << 12;
        const at_tx_tfd = 20 << 12;
        const at_cmd = 36 << 12;
        const at_tx = 164 << 12;
        const at_rx = 292 << 12;
        // The second transmit queue's; its byte counts follow the first's.
        const at_tx_tfd_2 = 804 << 12;
        const at_tx_2 = 820 << 12;
        const slot = 2048;

        io: *Io,
        mem: Memory,
        platform: Platform,
        link_ltr: bool = false,
        fw: *const Firmware = undefined,
        revision: u32 = 0,
        mac: [6]u8 = @splat(0),
        channels: [channel_order.len]u8 = undefined,
        channel_count: usize = 0,
        lar: bool = false,

        cmd_at: u8 = 0,
        answer: [1024]u8 = undefined,
        answer_len: usize = 0,
        answer_state: enum { idle, waiting, done, refused } = .idle,
        /// What was last asked of the firmware, for the log.
        last_command: [2]u8 = .{ 0, 0 },

        rx_at: u16 = 0,
        /// Everything without a traffic class, and best effort.
        tx: [2]Queue = .{ .{}, .{} },
        tx_five: bool = false,
        tx_failed: u32 = 0,
        /// Reports of frames sent several in one.
        tx_joined: u32 = 0,
        /// The last things the firmware said that nothing here listens to
        /// (group << 8 | code), for the log when it stops sending.
        unheard: [6]u16 = @splat(0),

        alive: enum { no, ok, bad } = .no,
        initialized: bool = false,
        scanning: bool = false,
        /// The firmware's promise to stay on the access point's channel.
        protection: enum { none, asked, held } = .none,
        missed_beacons: u32 = 0,
        faulted: bool = false,
        lmac_error: u32 = 0,
        umac_error: u32 = 0,
        added: packed struct { phy: bool = false, mac: bool = false, binding: bool = false, station: bool = false, pairwise: bool = false, association: bool = false } = .{},
        group_keys: u4 = 0,

        const Queue = struct {
            added: bool = false,
            id: u8 = 0,
            at: u8 = 0,
            done: u8 = 0,
            /// When a frame last left it, or came to it while empty.
            moved: u64 = 0,
        };
        const queue_class = [2]u8{ 15, 0 };

        // Registers.
        fn rd(d: *Self, reg: u32) u32 {
            return d.io.read32(reg);
        }
        fn wr(d: *Self, reg: u32, v: u32) void {
            d.io.write32(reg, v);
        }
        fn set(d: *Self, reg: u32, bits: u32) void {
            d.wr(reg, d.rd(reg) | bits);
        }
        fn clear(d: *Self, reg: u32, bits: u32) void {
            d.wr(reg, d.rd(reg) & ~bits);
        }
        fn wait(d: *Self, reg: u32, mask: u32, want: u32, us: u64) bool {
            const end = d.io.nowUs() + us;
            while (true) {
                if (d.rd(reg) & mask == want) return true;
                if (d.io.nowUs() >= end) return false;
                d.io.delay(10);
            }
        }
        /// Peripheral registers, reachable only while the chip is held awake.
        fn hold(d: *Self) Error!void {
            d.set(csr.control, 8);
            d.io.delay(2);
            if (!d.wait(csr.control, 0x11, 1, 150_000)) return error.AccessTimeout;
        }
        fn drop(d: *Self) void {
            d.clear(csr.control, 8);
        }
        fn prphRead(d: *Self, reg: u32) u32 {
            d.wr(csr.prph_read_addr, (reg & 0xfffff) | 3 << 24);
            return d.rd(csr.prph_read);
        }
        fn prphWrite(d: *Self, reg: u32, v: u32) void {
            d.wr(csr.prph_write_addr, (reg & 0xfffff) | 3 << 24);
            d.wr(csr.prph_write, v);
        }
        fn at(d: *Self, comptime T: type, offset: usize) T {
            return @ptrFromInt(d.mem.rings + offset);
        }

        // Power.
        fn cardReady(d: *Self) bool {
            d.set(csr.config, 0x400000);
            if (!d.wait(csr.config, 0x400000, 0x400000, 50)) return false;
            d.set(csr.mailbox_set, 0x20);
            return true;
        }
        /// The management engine may hold the card: ask for it.
        fn prepare(d: *Self) Error!void {
            if (d.cardReady()) return;
            d.set(csr.link_power, 0x80000000);
            d.io.delay(1000);
            for (0..10) |_| {
                d.set(csr.config, 0x08000000);
                const end = d.io.nowUs() + 150_000;
                while (d.io.nowUs() < end) {
                    if (d.cardReady()) return;
                    d.io.delay(200);
                }
                d.io.delay(25_000);
            }
            return error.CardNotReady;
        }
        fn softReset(d: *Self) void {
            d.set(csr.reset, 0x80);
            d.io.delay(5000);
        }
        fn clock(d: *Self) Error!void {
            d.set(csr.control, 4);
            d.io.delay(20);
            if (!d.wait(csr.control, 1, 1, 25_000)) return error.ClockTimeout;
        }
        fn powerUp(d: *Self) Error!void {
            d.set(csr.gio_chicken, 0x800000);
            d.set(csr.hpet, 0xffff0000);
            d.set(csr.config, 0x80000);
            d.set(csr.gio, 2);
            try d.clock();
        }
        pub fn radioOff(d: *Self) bool {
            return d.rd(csr.control) & 0x08000000 == 0;
        }

        /// The revision and radio, read before the firmware is chosen.
        pub fn probe(d: *Self) Error!u32 {
            const raw = d.rd(csr.revision);
            if (raw == 0xffffffff or raw == 0) return error.NoDevice;
            d.revision = normalizeRevision(raw);
            return d.revision;
        }
        pub fn radioId(d: *Self) u32 {
            return d.rd(csr.rf_id);
        }

        /// From any state to a configured radio, ready to scan.
        pub fn start(d: *Self, fw: *const Firmware) Error!void {
            if (fw.pages() > Memory.firmware_pages) return error.BadFirmware;
            d.* = .{ .io = d.io, .mem = d.mem, .platform = d.platform, .link_ltr = d.link_ltr, .fw = fw, .revision = d.revision };
            _ = try d.probe();
            d.wr(csr.int_mask, 0);
            try d.prepare();
            const hpm = d.prphRead(prph.hpm_debug);
            if (hpm != 0xa5a5a5a0 and hpm & 0x1000 != 0) {
                if (d.prphRead(prph.write_protect) & 0x1000 != 0) return error.PersistenceLocked;
                d.prphWrite(prph.hpm_debug, hpm & ~@as(u32, 0x1000));
            }
            d.softReset();
            try d.clock();
            {
                try d.hold();
                defer d.drop();
                d.prphWrite(prph.hipm, d.prphRead(prph.hipm) | 0x400);
                d.io.delay(20);
                d.prphWrite(prph.hipm, d.prphRead(prph.hipm) | 3);
                d.io.delay(20);
                d.prphWrite(prph.hipm, d.prphRead(prph.hipm) & ~@as(u32, 0x400));
            }
            d.softReset();
            try d.powerUp();
            {
                try d.hold();
                defer d.drop();
                d.prphWrite(prph.chicken, 0x1000000); // the plain cause registers, not MSI-X's
            }
            if (d.radioOff()) return error.RadioOff;
            try d.load();
            try d.configure();
        }

        fn load(d: *Self) Error!void {
            d.wr(csr.int, 0xffffffff);
            d.wr(csr.int_mask, 0);
            d.wr(csr.fh_int, 0xffffffff);
            d.wr(csr.gp1_clear, 2);
            d.wr(csr.gp1_clear, 4);
            d.wr(csr.int, 0xffffffff);
            try d.powerUp();
            const phy = d.fw.phy;
            const shape = (d.revision & 0xc) | (d.revision & 3) | (phy & 3) << 10 | (phy >> 2 & 3) << 14 | (phy >> 4 & 3) << 12;
            d.wr(csr.config, (d.rd(csr.config) & ~@as(u32, 0xff0f)) | shape);
            d.io.write8(csr.coalescing, 0x40);
            d.set(csr.shadow, 0x800fffff);

            const rings = d.at([*]u8, 0);
            @memset(rings[0..at_rx], 0);
            const base = d.mem.rings;
            const ctx = d.at(*[1792]u8, at_context);
            contextInfo(ctx, @truncate(d.rd(csr.revision)), .{
                .free = base + at_free,
                .used = base + at_used,
                .status = base + at_status,
                .commands = base + at_cmd_tfd,
            });
            var where = d.mem.firmware;
            for (d.fw.sections[0..d.fw.count()], 0..) |s, i| {
                @memcpy(@as([*]u8, @ptrFromInt(where))[0..s.len], s);
                const entry = if (i < d.fw.lmac)
                    704 + 8 * i
                else if (i < d.fw.lmac + d.fw.umac)
                    192 + 8 * (i - d.fw.lmac)
                else
                    1216 + 8 * (i - d.fw.lmac - d.fw.umac);
                put64(ctx, entry, where);
                where += std.mem.alignForward(usize, s.len, 4096);
            }
            d.io.barrier();
            d.wr(csr.int_mask, 0x80000001);
            // (two halves: a 64-bit write does not take on this chip)
            d.wr(csr.context, @truncate(base + at_context));
            d.wr(csr.context + 4, @intCast((base + at_context) >> 32));
            {
                try d.hold();
                defer d.drop();
                d.prphWrite(prph.mac_ltr, 15);
                d.prphWrite(prph.umac_ltr, 0x88fa88fa); // 250 µs until the firmware sets its own
                d.prphWrite(prph.cpu_run, 1);
            }
            const end = d.io.nowUs() + 2_000_000;
            var posted = false;
            while (d.io.nowUs() < end) {
                const cause = d.rd(csr.int);
                if (cause & 0x22000000 != 0 and cause != 0xffffffff) return error.FirmwareFault;
                if (!posted and cause & 1 != 0) {
                    d.wr(csr.int, cause);
                    // The firmware has set up the receive queue: fill it.
                    for (0..rx_count) |i| d.postBuffer(i, i);
                    d.io.barrier();
                    d.wr(csr.rx_write_pointer, 8);
                    d.wr(csr.int_mask, 0xba0000cb);
                    posted = true;
                }
                if (posted) {
                    d.drain();
                    if (d.alive == .bad) return error.FirmwareFault;
                    if (d.alive == .ok) return;
                }
                d.io.delay(50);
            }
            return error.AliveTimeout;
        }

        fn configure(d: *Self) Error!void {
            try d.sendWord(2, 0x03, 2);
            try d.sendWord(0xc, 0x00, 0);
            const end = d.io.nowUs() + 2_000_000;
            while (!d.initialized) {
                if (d.faulted) return error.FirmwareFault;
                if (d.io.nowUs() >= end) return error.CommandTimeout;
                d.poll();
                d.io.delay(20);
            }
            try d.readAddress();
            try d.sendWord(0xc, 0x02, 0);
            if (d.answer_len != 468) return error.BadAnswer;
            const five = get32(&d.answer, 8) & 2 != 0;
            d.lar = get32(&d.answer, 20) != 0 and d.fw.hasCapa(1);
            d.channelMap(d.answer[28..468], five);
            try d.sendWord(1, 0x98, d.fw.txAntennas());
            {
                const b = d.begin(1, 0x9b, 8); // Bluetooth coexistence: Wi-Fi only
                put32(b, 0, 3);
                try d.finish();
            }
            {
                const b = d.begin(2, 0x01, 8);
                put32(b, 0, d.platform.ltr_delay << 2 | @as(u32, if (d.platform.low_latency_crystal) 2 else 0));
                put32(b, 4, d.platform.crystal_us);
                try d.finish();
            }
            if (d.fw.hasCapa(12)) try d.sendWord(5, 0x00, 0);
            if (d.link_ltr) {
                put32(d.begin(1, 0xee, 32), 0, 1);
                try d.finish();
            }
            if (d.fw.hasCapa(74)) {
                _ = d.begin(4, 0x04, 20); // the firmware watches the temperature
                try d.finish();
            }
            try d.sendWord(1, 0x77, 0); // always awake
            if (d.lar) {
                const b = d.begin(1, 0xc8, 28); // regulatory: where the firmware thinks we are
                put16(b, 0, 0x5a5a);
                b[2] = 0x10;
                try d.finish();
                const n: usize = if (d.answer_len >= 20) get32(&d.answer, 16) else 0;
                if (n != 0 and n <= (d.answer_len - 20) / 4) d.channelMap(d.answer[20..][0 .. 4 * n], five);
            }
            {
                const b = d.begin(1, 0x0c, 12);
                put32(b, 4, d.fw.txAntennas());
                put32(b, 8, d.fw.rxAntennas());
                try d.finish();
            }
            _ = d.begin(1, 0xd2, 60); // every beacon, unfiltered
            try d.finish();
        }

        fn readAddress(d: *Self) Error!void {
            try d.hold();
            defer d.drop();
            for ([_]u32{ csr.mac_strap, csr.mac_otp }) |reg| {
                const a = d.rd(reg);
                const b = d.rd(reg + 4);
                std.mem.writeInt(u32, d.mac[0..4], a, .big);
                std.mem.writeInt(u16, d.mac[4..6], @truncate(b), .big);
                // (the second is what an unprogrammed card says)
                if (d.mac[0] & 1 == 0 and !std.mem.allEqual(u8, &d.mac, 0) and
                    !std.mem.eql(u8, &d.mac, &.{ 0x02, 0xcc, 0xaa, 0xff, 0xee, 0x00 })) return;
            }
            return error.NoAddress;
        }

        fn channelMap(d: *Self, flags: []const u8, five: bool) void {
            d.channel_count = 0;
            for (channel_order, 0..) |ch, i| {
                if (4 * i + 4 > flags.len) break;
                if (get32(flags, 4 * i) & 1 == 0 or (is5GHz(ch) and !five)) continue;
                d.channels[d.channel_count] = ch;
                d.channel_count += 1;
            }
        }

        // Commands: one at a time, each waited for.
        fn begin(d: *Self, group: u8, op: u8, len: usize) []u8 {
            const b = d.at([*]u8, at_cmd + @as(usize, d.cmd_at) * slot)[0..slot];
            @memset(b[0 .. 8 + len], 0);
            b[0] = op;
            b[1] = group;
            b[2] = d.cmd_at;
            put16(b, 4, @intCast(len));
            d.last_command = .{ group, op };
            return b[8..][0..len];
        }
        fn fixed(d: *Self, group: u8, op: u8, comptime len: usize) *[len]u8 {
            return d.begin(group, op, len)[0..len];
        }
        fn finish(d: *Self) Error!void {
            if (d.faulted) return error.FirmwareFault;
            const where = d.mem.rings + at_cmd + @as(u64, d.cmd_at) * slot;
            const b: [*]const u8 = @ptrFromInt(where);
            const len = 8 + @as(usize, get16(b[0..8], 4));
            const t = d.at(*[256]u8, at_cmd_tfd + @as(usize, d.cmd_at) * 256);
            segment(t, 0, where, @min(len, 20));
            if (len > 20) segment(t, 1, where + 20, len - 20);
            put16(t, 0, if (len > 20) 2 else 1);
            d.answer_state = .waiting;
            d.answer_len = 0;
            d.cmd_at +%= 1;
            d.io.barrier();
            d.wr(csr.write_pointer, d.cmd_at);
            const end = d.io.nowUs() + 1_000_000;
            while (d.answer_state == .waiting) {
                d.poll();
                if (d.faulted) return error.FirmwareFault;
                if (d.answer_state != .waiting) break;
                if (d.io.nowUs() >= end) {
                    d.answer_state = .idle;
                    return error.CommandTimeout;
                }
                d.io.delay(5);
            }
            const refused = d.answer_state == .refused;
            d.answer_state = .idle;
            if (refused) return error.CommandRefused;
        }
        fn sendWord(d: *Self, group: u8, op: u8, v: u32) Error!void {
            put32(d.begin(group, op, 4), 0, v);
            try d.finish();
        }
        /// The answer's status word must be `want` under `mask`.
        fn expect(d: *Self, mask: u32, want: u32) Error!void {
            if (d.answer_len < 4 or get32(&d.answer, 0) & mask != want) return error.CommandRefused;
        }
        fn segment(t: *[256]u8, i: usize, where: u64, len: usize) void {
            put16(t, 2 + 10 * i, @intCast(len));
            put64(t, 4 + 10 * i, where);
        }

        // Receiving.
        fn postBuffer(d: *Self, place: usize, id: usize) void {
            const where = d.mem.rings + at_rx + id * 4096;
            // A buffer the chip has not written holds no packet.
            put32(@as(*[4]u8, @ptrFromInt(where)), 0, 0x55550000);
            d.at(*[rx_count]u64, at_free)[place] = where | id;
        }
        fn drain(d: *Self) void {
            const status: *const volatile u16 = d.at(*const volatile u16, at_status);
            const closed = status.* & (rx_count - 1);
            if (closed == d.rx_at) return;
            d.io.barrier();
            while (d.rx_at != closed) {
                const id = d.at(*const [rx_count]u32, at_used)[d.rx_at] & 0xfff;
                if (id < rx_count) {
                    const p: [*]const u8 = @ptrFromInt(d.mem.rings + at_rx + @as(u64, id) * 4096);
                    var packets = Packets{ .buffer = p[0..4096] };
                    while (packets.next()) |packet| d.dispatch(packet);
                    d.postBuffer(d.rx_at, id);
                }
                d.rx_at = (d.rx_at + 1) & (rx_count - 1);
            }
            d.io.barrier();
            // One short of the read position, in eights.
            d.wr(csr.rx_write_pointer, (closed -% 1) & (rx_count - 1) & ~@as(u32, 7));
        }
        /// Take what the chip has: frames go to `Io.mpdu`.
        pub fn poll(d: *Self) void {
            const cause = d.rd(csr.int);
            if (cause == 0xffffffff or cause & 0xfffffff0 == 0xa5a5a5a0) {
                d.faulted = true;
                return;
            }
            if (cause != 0) {
                d.wr(csr.int, cause);
                d.wr(csr.fh_int, d.rd(csr.fh_int));
                if (cause & 0x22000000 != 0) d.faulted = true;
            }
            d.drain();
        }

        fn dispatch(d: *Self, p: Packet) void {
            // Answers come back in the group they were sent in; the oldest
            // notices may still say group 0.
            const group = if (p.group == 0) 1 else p.group;
            if (!p.notice and p.queue == 0 and d.answer_state == .waiting and
                p.index +% 1 == d.cmd_at and p.op == d.last_command[1])
            {
                d.answer_len = @min(p.data.len, d.answer.len);
                @memcpy(d.answer[0..d.answer_len], p.data[0..d.answer_len]);
                d.answer_state = if (p.failed) .refused else .done;
                return;
            }
            const b = p.data;
            switch (@as(u16, group) << 8 | p.op) {
                0x101 => if (b.len >= 144) {
                    d.lmac_error = get32(b, 20);
                    d.umac_error = get32(b, 108);
                    d.alive = if (get16(b, 0) == 0xcafe) .ok else .bad;
                } else {
                    d.alive = .bad;
                },
                0x104 => d.initialized = true,
                0x1c1 => if (Mpdu.parse(b)) |m| d.io.mpdu(m),
                0x11c => d.transmitted(b),
                0x1c5 => d.transmittedJoined(b),
                0x10f => d.scanning = false,
                0x4fe => d.faulted = true, // too hot: the firmware switched the radio off
                0x1a2, 0x3f6 => if (b.len >= 8) {
                    d.missed_beacons = get32(b, 4);
                },
                0x3fb => if (b.len >= 16 and get32(b, 12) == 0) {
                    d.protection = if (get32(b, 4) == 1 and get32(b, 8) == 1) .held else .none;
                },
                else => |what| if (p.notice and d.unheard[0] != what) {
                    std.mem.copyBackwards(u16, d.unheard[1..], d.unheard[0 .. d.unheard.len - 1]);
                    d.unheard[0] = what;
                },
            }
        }

        // Scanning.
        pub fn scan(d: *Self) Error!void {
            scanCommand(d.fixed(1, 0x0d, scan_size), d.channels[0..d.channel_count], d.mac);
            // (its notice may arrive with the answer)
            d.scanning = true;
            errdefer d.scanning = false;
            try d.finish();
        }
        pub fn stopScan(d: *Self) Error!void {
            if (!d.scanning) return;
            _ = d.begin(1, 0x0e, 8);
            d.finish() catch |err| if (err != error.CommandRefused) return err; // (it had just ended)
            const end = d.io.nowUs() + 1_000_000;
            while (d.scanning and d.io.nowUs() < end) {
                d.poll();
                if (d.faulted) return error.FirmwareFault;
                d.io.delay(50);
            }
            d.scanning = false;
        }

        // An access point.

        /// Its channel, its record and a transmit queue; the firmware then
        /// stays on the channel while the caller associates.
        pub fn attach(d: *Self, link: Link) Error!void {
            errdefer d.detach(link) catch {};
            phyCommand(d.fixed(1, 0x08, 32), .add, link.channel);
            try d.finish();
            d.added.phy = true;
            const antennas = d.fw.rxAntennas();
            receiveChainCommand(d.fixed(5, 0x08, 32), antennas, if (link.ht != null and @popCount(antennas) > 1) 2 else 1);
            try d.finish();
            macCommand(d.fixed(1, 0x28, 148), .add, link);
            try d.finish();
            d.added.mac = true;
            bindingCommand(d.fixed(1, 0x2b, 28), .add);
            try d.finish();
            try d.expect(0xffffffff, 0);
            d.added.binding = true;
            stationCommand(d.fixed(1, 0x18, 48), false, link, d.fw.txAntennas());
            try d.finish();
            try d.expect(0xff, 1);
            d.added.station = true;
            try d.addQueue(0);
            if (link.wmm) try d.addQueue(1);
            d.missed_beacons = 0;
            d.tx_five = is5GHz(link.channel);
            const s = d.begin(3, 0x05, 24);
            put32(s, 4, 1);
            put32(s, 12, @as(u32, link.timing.interval) * 9);
            d.protection = .asked;
            try d.finish();
        }

        fn addQueue(d: *Self, i: u1) Error!void {
            const q = d.fixed(5, 0x17, 36);
            put32(q, 4, 1);
            q[8] = queue_class[i];
            put32(q, 16, 5); // 256 frames
            put64(q, 20, d.mem.rings + at_bytes + @as(u64, i) * 1024);
            put64(q, 28, d.mem.rings + @as(u64, if (i == 0) at_tx_tfd else at_tx_tfd_2));
            try d.finish();
            if (d.answer_len < 6) return error.BadAnswer;
            const id = get16(&d.answer, 0);
            if (id == 0 or id > 127) return error.BadAnswer;
            const at_frame: u8 = @truncate(get16(&d.answer, 4));
            d.tx[i] = .{ .added = true, .id = @intCast(id), .at = at_frame, .done = at_frame };
        }

        /// The access point accepted us.
        pub fn associated(d: *Self, link: Link) Error!void {
            stationCommand(d.fixed(1, 0x18, 48), true, link, d.fw.txAntennas());
            try d.finish();
            try d.expect(0xff, 1);
            d.added.association = true;
            macCommand(d.fixed(1, 0x28, 148), .modify, link);
            try d.finish();
            if (!d.fw.hasApi(68)) {
                fifoCommand(d.fixed(1, 0xd1, 92), true);
                try d.finish();
            }
            const m = d.begin(1, 0xd0, 12); // all multicast
            m[0] = 1;
            m[3] = 1;
            m[4..10].* = link.bssid;
            try d.finish();
            put16(d.begin(1, 0xa9, 40), 6, 25); // keep-alive, seconds
            try d.finish();
            rateCommand(d.fixed(5, 0x0f, 28), link, d.fw.txAntennas());
            try d.finish();
        }

        /// The access point's timing became known after `associated`.
        pub fn updateTiming(d: *Self, link: Link) Error!void {
            macCommand(d.fixed(1, 0x28, 148), .modify, link);
            try d.finish();
        }

        pub fn installKey(d: *Self, id: u8, group: bool, key: [16]u8) Error!void {
            const bit = @as(u4, 1) << @as(u2, @truncate(id));
            if (if (group) d.group_keys & bit != 0 else d.added.pairwise) try d.removeKey(id, group);
            keyCommand(d.fixed(5, 0x18, 80), .add, id, group, key);
            try d.finish();
            if (group) d.group_keys |= bit else d.added.pairwise = true;
        }
        fn removeKey(d: *Self, id: u8, group: bool) Error!void {
            keyCommand(d.fixed(5, 0x18, 80), .remove, id, group, @splat(0));
            try d.finish();
            if (group) d.group_keys &= ~(@as(u4, 1) << @as(u2, @truncate(id))) else d.added.pairwise = false;
        }

        /// Everything `attach` and the keys added, taken back in reverse. An
        /// error means the firmware's state is unknown: start again.
        pub fn detach(d: *Self, link: Link) Error!void {
            if (d.protection != .none) {
                put32(d.begin(3, 0x05, 24), 4, 3);
                d.finish() catch |err| if (err != error.CommandRefused) return err; // (it had just ended)
                d.protection = .none;
            }
            for (0..4) |i| if (d.group_keys >> @intCast(i) & 1 != 0) try d.removeKey(@intCast(i), true);
            if (d.added.pairwise) try d.removeKey(0, false);
            if (d.added.station) {
                drainCommand(d.fixed(1, 0x18, 48), true);
                try d.finish();
                put16(d.begin(1, 0x1e, 8), 4, 0xffff);
                try d.finish();
                drainCommand(d.fixed(1, 0x18, 48), false);
                try d.finish();
                // The firmware must not think itself associated with a
                // station that goes.
                if (d.added.association) {
                    if (!d.fw.hasApi(68)) {
                        fifoCommand(d.fixed(1, 0xd1, 92), false);
                        try d.finish();
                    }
                    var gone = link;
                    gone.aid = 0;
                    try d.updateTiming(gone);
                    d.added.association = false;
                }
                for (&d.tx, queue_class) |*queue, class| if (queue.added) {
                    const q = d.begin(5, 0x17, 36);
                    put32(q, 0, 1);
                    put32(q, 4, 1);
                    put32(q, 8, class);
                    try d.finish();
                    queue.added = false;
                };
                _ = d.begin(1, 0x19, 4);
                try d.finish();
                d.added.station = false;
            }
            if (d.added.binding) {
                bindingCommand(d.fixed(1, 0x2b, 28), .remove);
                try d.finish();
                d.added.binding = false;
            }
            if (d.added.mac) {
                macCommand(d.fixed(1, 0x28, 148), .remove, link);
                try d.finish();
                d.added.mac = false;
            }
            if (d.added.phy) {
                phyCommand(d.fixed(1, 0x08, 32), .remove, link.channel);
                try d.finish();
                d.added.phy = false;
            }
        }

        // Sending.
        pub fn queued(d: *const Self) u8 {
            return @max(d.tx[0].at -% d.tx[0].done, d.tx[1].at -% d.tx[1].done);
        }
        /// A frame in two parts after its 802.11 header: 24 bytes, or 26 with
        /// a traffic class (a data frame, where the link has WMM). Management,
        /// multicast and `slow` frames go at the band's lowest rate; the
        /// firmware picks the others'. With the header's protected bit the
        /// chip adds the CCMP header and encrypts.
        pub fn send(d: *Self, header: []const u8, parts: [2][]const u8, slow: bool) bool {
            const len = parts[0].len + parts[1].len;
            const class = header[0] & 0x8c == 0x88;
            std.debug.assert(header.len == @as(usize, if (class) 26 else 24));
            const queue = &d.tx[@intFromBool(class)];
            if (!queue.added or d.faulted or len > slot - 64 or queue.at -% queue.done >= 240) return false;
            const where = d.mem.rings + @as(u64, if (class) at_tx_2 else at_tx) + @as(u64, queue.at) * slot;
            const b = @as([*]u8, @ptrFromInt(where))[0..slot];
            @memset(b[0..64], 0);
            b[0] = 0x1c;
            b[2] = queue.at;
            b[3] = queue.id;
            put16(b, 4, @intCast(header.len + len));
            // The header's length in half-words; two bytes fill 26 up to 28.
            put16(b, 6, if (class) 13 << 8 | 1 << 13 else 12 << 8);
            const own_rate = slow or header[0] & 0x0c != 8 or header[4] & 1 != 0;
            var flags: u32 = if (header[1] & 0x40 == 0) 2 else 0;
            if (own_rate) {
                flags |= 1;
                // 1 Mbit/s, or 6 Mbit/s where there is no CCK.
                put32(b, 20, if (d.tx_five) 0x4100 else 0x4000);
            }
            put32(b, 8, flags);
            @memcpy(b[24..][0..header.len], header);
            @memcpy(b[64..][0..parts[0].len], parts[0]);
            @memcpy(b[64 + parts[0].len ..][0..parts[1].len], parts[1]);
            const t = d.at(*[256]u8, @as(usize, if (class) at_tx_tfd_2 else at_tx_tfd) + @as(usize, queue.at) * 256);
            segment(t, 0, where, 20);
            segment(t, 1, where + 20, if (class) 32 else 28);
            segment(t, 2, where + 64, len);
            put16(t, 0, if (len == 0) 2 else 3);
            const bytes = d.at(*[640]u8, @as(usize, at_bytes) + if (class) @as(usize, 1024) else 0);
            put16(bytes, 2 * @as(usize, queue.at), @intCast((header.len + len + 3) / 4));
            if (queue.at == queue.done) queue.moved = d.io.nowUs();
            queue.at +%= 1;
            d.io.barrier();
            d.wr(csr.write_pointer, @as(u32, queue.id) << 16 | queue.at);
            return true;
        }

        /// Frames have waited this long and none left: the firmware no longer
        /// sends (it gives up on a frame well before). Only a restart helps.
        pub fn stuck(d: *Self, us: u64) bool {
            const now = d.io.nowUs();
            for (&d.tx) |*q| if (q.added and q.at != q.done and now -% q.moved > us) return true;
            return false;
        }

        /// Everything before `next` has left queue `id`. (The firmware counts
        /// on to 4096, past the ring's 256.)
        fn left(d: *Self, id: u16, next: u8) void {
            for (&d.tx) |*q| if (q.added and q.id == id) {
                if (next == q.done or next -% q.done > q.at -% q.done) return;
                q.done = next;
                q.moved = d.io.nowUs();
            };
        }

        /// Several frames sent in one and acknowledged together.
        fn transmittedJoined(d: *Self, b: []const u8) void {
            if (b.len < 32) return;
            d.tx_joined +%= 1;
            const n = get16(b, 28);
            for (0..n) |i| {
                const at_queue = 32 + 8 * i;
                if (b.len < at_queue + 8) return;
                d.left(get16(b, at_queue), @truncate(get16(b, at_queue + 2)));
            }
        }

        fn transmitted(d: *Self, b: []const u8) void {
            // (of several in one, `transmittedJoined` tells)
            if (b.len < 48 or b[0] != 1) return;
            const status = b[40];
            if (status != 1 and status != 2) d.tx_failed +%= 1;
            d.left(get16(b, 36), @truncate(get32(b, 44)));
        }

        /// The firmware's own account of a fault: words from its two error
        /// tables (valid, error, ..., data).
        pub fn faultWords(d: *Self, lower: bool, out: []u32) bool {
            const table = if (lower) d.lmac_error else d.umac_error;
            if (table < 0x400000) return false;
            d.hold() catch return false;
            defer d.drop();
            d.wr(csr.mem_read_addr, table);
            for (out) |*w| w.* = d.rd(csr.mem_read);
            return true;
        }

        /// Quiet: no DMA, no radio. `start` brings it back.
        pub fn stop(d: *Self) void {
            d.wr(csr.int_mask, 0);
            if (d.hold()) |_| {
                d.prphWrite(prph.rx_dma, 0);
                for (0..1000) |_| {
                    if (d.prphRead(prph.rx_status) & 0x80000000 != 0) break;
                    d.io.delay(10);
                }
                d.drop();
            } else |_| {}
            d.set(csr.reset, 0x200);
            _ = d.wait(csr.reset, 0x100, 0x100, 100);
            d.clear(csr.control, 4);
            d.softReset();
            d.added = .{};
            d.tx = .{ .{}, .{} };
            d.group_keys = 0;
            d.scanning = false;
        }
    };
}

test {
    _ = @import("intel_wifi_test.sig");
}
