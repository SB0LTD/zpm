//! An AX201 for host tests: registers, rings and firmware answers, as far as
//! `intel_wifi.Device` uses them. It checks what the chip would refuse (a
//! descriptor that does not add up, a command out of order) and fails loudly.
const std = @import("std");
const wifi = @import("intel_wifi.sig");
const Memory = wifi.Memory;

fn put16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .little);
}
fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}
fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}
fn get64(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .little);
}

// ── A firmware file with the real one's declarations ────────────────────────

pub const versions = [_][4]u8{ // command, group, command version, answer version
    .{ 0x01, 0, 99, 6 }, .{ 0x08, 1, 4, 0 }, .{ 0x0d, 1, 15, 0 }, .{ 0x18, 1, 12, 2 },
    .{ 0x1c, 1, 9, 7 },  .{ 0x28, 1, 5, 0 }, .{ 0x2b, 1, 2, 1 },  .{ 0xc8, 1, 1, 5 },
    .{ 0x01, 2, 2, 0 },  .{ 0x05, 3, 1, 0 }, .{ 0x08, 5, 2, 0 },  .{ 0x0f, 5, 4, 0 },
    .{ 0x17, 5, 3, 2 },  .{ 0x18, 5, 1, 0 },
};

pub fn firmwareFile(out: []u8) []u8 {
    @memset(out, 0);
    put32(out, 4, 0x0a4c5749);
    var n: usize = 88;
    const Add = struct {
        fn tlv(b: []u8, at: *usize, kind: u32, body: []const u8) void {
            put32(b, at.*, kind);
            put32(b, at.* + 4, @intCast(body.len));
            @memcpy(b[at.* + 8 ..][0..body.len], body);
            at.* += 8 + std.mem.alignForward(usize, body.len, 4);
        }
        fn section(b: []u8, at: *usize, address: u32, len: usize, fill: u8) void {
            var s: [6000]u8 = undefined;
            @memset(s[0 .. len + 4], fill);
            put32(&s, 0, address);
            tlv(b, at, 19, s[0 .. len + 4]);
        }
    };
    Add.section(out, &n, 0x404000, 5000, 0xa1);
    Add.section(out, &n, 0x800000, 33, 0xa2);
    Add.section(out, &n, 0xffffcccc, 0, 0);
    Add.section(out, &n, 0xc0080000, 700, 0xb1);
    Add.section(out, &n, 0xaaaabbbb, 0, 0);
    Add.section(out, &n, 0x1000000, 4096, 0xc1);
    Add.tlv(out, &n, 23, &.{ 0x18, 0, 0x33, 0 });
    Add.tlv(out, &n, 30, &.{ 0, 0, 0, 0, 2, 2, 0, 0 }); // LAR, DS parameter set
    Add.tlv(out, &n, 30, &.{ 2, 0, 0, 0, 0, 4, 0, 2 }); // CT-kill, 11ax MCC answers
    Add.tlv(out, &n, 48, std.mem.asBytes(&versions));
    return out[0..n];
}

// ── The chip ────────────────────────────────────────────────────────────────

pub const Chip = struct {
    /// Aligned host memory for `Memory`.
    ram: []align(4096) u8,
    regs: [0x2000 / 4]u32 = @splat(0),
    prph_at: u32 = 0,
    prph: [0x100000 / 4]u32 = @splat(0),
    now: u64 = 0,
    /// Where frames for the host go (`Io.mpdu`).
    heard: ?*const fn (wifi.Mpdu) void = null,
    /// Where frames the host sends go.
    sent: ?*const fn (header: []const u8, body: []const u8, encrypt: bool) void = null,

    running: bool = false,
    context: u64 = 0,
    closed: u16 = 0,
    commands_done: u8 = 0,
    /// Commands in the order they came: group << 8 | command.
    log: [512]u16 = undefined,
    log_len: usize = 0,
    phy: u8 = 0,
    mac: bool = false,
    binding: bool = false,
    station: bool = false,
    associated: bool = false,
    gathering: bool = false,
    queues: [2]Queue = .{ .{}, .{} },
    /// The access point's record as last told (flags), and the rates.
    station_flags: u32 = 0,
    rates: [28]u8 = @splat(0),
    qos_flags: u32 = 0,
    /// Frames from the air were several in one: which part the next is.
    part: ?u8 = null,
    pairwise: ?[16]u8 = null,
    group: [4]?[16]u8 = @splat(null),
    scan_channels: [67]u8 = undefined,
    scan_count: usize = 0,
    boots: usize = 0,
    // What to go wrong.
    radio_switch_off: bool = false,
    never_alive: bool = false,
    refuse: ?u16 = null,
    mute: ?u16 = null,
    pack: bool = false,
    /// Frames are taken from the queues but never sent.
    stuck: bool = false,
    /// Best effort frames go several in one, and are reported that way.
    joins: bool = false,

    /// Without a class (1), and best effort (2).
    const Queue = struct { on: bool = false, tfds: u64 = 0, byte_counts: u64 = 0, done: u32 = 0 };
    const rx_at = 292 * 4096;

    pub fn memory(self: *Chip) Memory {
        const base = @intFromPtr(self.ram.ptr);
        return .{ .rings = base, .firmware = base + Memory.ring_pages * 4096 };
    }
    pub const ram_bytes = (Memory.ring_pages + Memory.firmware_pages) * 4096;

    // Io.
    pub fn read32(c: *Chip, reg: u32) u32 {
        return switch (reg) {
            0x024 => blk: {
                var v = c.regs[reg / 4] & ~@as(u32, 0x08000011);
                if (v & 4 != 0) v |= 1;
                if (!c.radio_switch_off) v |= 0x08000000;
                break :blk v;
            },
            0x028 => 0x332, // QU, step C
            0x450 => c.prph[(c.prph_at & 0xfffff) / 4],
            0x388 => 0x00112233, // the address, as the fuses keep it
            0x38c => 0x00004455,
            else => c.regs[reg / 4],
        };
    }
    pub fn write32(c: *Chip, reg: u32, v: u32) void {
        switch (reg) {
            0x008, 0x010 => c.regs[reg / 4] &= ~v,
            0x020 => {
                c.regs[reg / 4] = 0;
                if (v & 0x80 != 0) {
                    c.running = false;
                    c.regs[0x24 / 4] &= ~@as(u32, 4);
                }
                if (v & 0x200 != 0) c.regs[reg / 4] = 0x100;
            },
            0x444, 0x448 => {
                c.awake();
                std.debug.assert(v >> 24 == 3);
                c.prph_at = v;
            },
            0x44c => {
                c.awake();
                c.prph[(c.prph_at & 0xfffff) / 4] = v;
                if (c.prph_at & 0xfffff == 0x05c44 and v == 1) c.boot();
                if (c.prph_at & 0xfffff == 0x09820 and v == 0) c.prph[0x09808 / 4] = 0x80000000;
            },
            0x460 => if (c.running) {
                if (v >> 16 == 0) c.commands(@truncate(v)) else c.frames(v >> 16, @truncate(v));
            },
            0x1c80 => {
                std.debug.assert(v & 7 == 0 and v < 512);
                if (c.running and v == 8 and c.closed == 0) c.alive();
            },
            else => c.regs[reg / 4] = v,
        }
    }
    pub fn write8(_: *Chip, reg: u32, v: u8) void {
        std.debug.assert(reg == 4 and v == 0x40);
    }
    pub fn nowUs(c: *Chip) u64 {
        return c.now;
    }
    pub fn delay(c: *Chip, us: u64) void {
        c.now += us;
    }
    pub fn barrier(_: *Chip) void {}
    pub fn mpdu(c: *Chip, m: wifi.Mpdu) void {
        if (c.heard) |f| f(m);
    }

    /// Peripheral registers answer only while the host holds the chip awake,
    /// except the two read before its clock runs.
    fn awake(c: *Chip) void {
        const held = c.regs[0x24 / 4] & 8 != 0;
        std.debug.assert(held or c.regs[0x24 / 4] & 4 == 0);
    }

    fn boot(c: *Chip) void {
        c.boots += 1;
        c.context = c.regs[0x40 / 4] | @as(u64, c.regs[0x44 / 4]) << 32;
        const info: *const [1792]u8 = @ptrFromInt(c.context);
        std.debug.assert(get16(info, 4) == 448 and get32(info, 8) == 0x990 and info[56] == 5);
        // Each list of sections is where the loader reads it.
        for ([_]struct { usize, usize, u8 }{ .{ 704, 2, 0xa1 }, .{ 192, 1, 0xb1 }, .{ 1216, 1, 0xc1 } }) |part| {
            for (0..part[1]) |i| {
                const section: [*]const u8 = @ptrFromInt(get64(info, part[0] + 8 * i));
                std.debug.assert(section[0] == part[2] + i);
            }
            std.debug.assert(get64(info, part[0] + 8 * part[1]) == 0);
        }
        c.closed = 0;
        c.commands_done = 0;
        c.phy = 0;
        c.mac = false;
        c.binding = false;
        c.station = false;
        c.associated = false;
        c.gathering = false;
        c.queues = .{ .{}, .{} };
        c.pairwise = null;
        c.group = @splat(null);
        c.running = true;
        if (!c.never_alive) c.regs[0x08 / 4] |= 1;
    }
    fn alive(c: *Chip) void {
        var b: [144]u8 = @splat(0);
        put16(&b, 0, 0xcafe);
        put32(&b, 20, 0x481000);
        put32(&b, 108, 0x491000);
        c.notice(0, 0x01, &b);
    }

    // Packets to the host.
    pub fn packet(c: *Chip, group: u8, op: u8, index: u8, queue: u8, data: []const u8) void {
        const info: *const [1792]u8 = @ptrFromInt(c.context);
        const free: *const [512]u64 = @ptrFromInt(get64(info, 24));
        const used: *[512]u32 = @ptrFromInt(get64(info, 32));
        const status: *u16 = @ptrFromInt(get64(info, 40));
        const place = c.closed & 511;
        const d = free[place];
        std.debug.assert(d & 0xfff < 512 and d & ~@as(u64, 0xfff) == @intFromPtr(c.ram.ptr) + rx_at + (d & 0xfff) * 4096);
        const b: *[4096]u8 = @ptrFromInt(d & ~@as(u64, 0xfff));
        var at: usize = 0;
        if (c.pack) { // an unknown notice first, in the same buffer
            put32(b, 0, 4 + 5);
            b[4..8].* = .{ 0xee, 4, 9, 0x80 };
            at = 64;
        }
        put32(b[at..], 0, @intCast(4 + data.len));
        b[at + 4 ..][0..4].* = .{ op, group, index, queue };
        @memcpy(b[at + 8 ..][0..data.len], data);
        const end = at + std.mem.alignForward(usize, 8 + data.len, 64);
        if (end + 4 <= 4096) put32(b, end, 0x55550000);
        used[place] = @intCast(d & 0xfff);
        c.closed = (c.closed + 1) & 511;
        status.* = c.closed;
        c.regs[0x08 / 4] |= 0x80000000;
    }
    pub fn notice(c: *Chip, group: u8, op: u8, data: []const u8) void {
        c.packet(group, op, 0, 0x80, data);
    }

    /// A frame off the air. Encrypted ones arrive as the chip leaves them:
    /// decrypted, the CCMP header still there.
    pub fn air(c: *Chip, frame: []const u8, channel: u8, dbm: u8, pn: ?u48) void {
        var b: [2048]u8 = @splat(0);
        const class = frame[0] & 0x8c == 0x88;
        const hl: usize = if (class) 26 else 24;
        const pad: usize = if (class) 2 else 0; // (after the CCMP header)
        var len = frame.len + pad;
        var status: u32 = 3;
        if (class) b[3] |= 0x20;
        if (c.part) |part| {
            b[3] |= 0x40;
            b[4] = part;
        }
        @memcpy(b[48..][0..hl], frame[0..hl]);
        if (pn) |n| {
            status |= 0x200 | 0x840;
            b[49] |= 0x40;
            put16(&b, 48 + hl, @truncate(n));
            b[51 + hl] = 0x20;
            put32(&b, 52 + hl, @intCast(n >> 16));
            len += 8;
        }
        @memcpy(b[48 + len - (frame.len - hl) ..][0 .. frame.len - hl], frame[hl..]);
        put16(&b, 0, @intCast(len));
        put32(&b, 12, status);
        b[32] = dbm;
        b[33] = dbm + 6;
        b[34] = channel;
        put32(&b, 36, @truncate(c.now));
        c.notice(1, 0xc1, b[0 .. 48 + len]);
    }

    pub fn fault(c: *Chip) void {
        c.regs[0x08 / 4] |= 0x02000000;
        c.running = false;
    }

    pub fn count(c: *const Chip, id: u16) usize {
        var n: usize = 0;
        for (c.log[0..c.log_len]) |v| n += @intFromBool(v == id);
        return n;
    }

    fn gather(tfd: *const [256]u8, out: []u8) []u8 {
        var n: usize = 0;
        for (0..get16(tfd, 0)) |i| {
            const len = get16(tfd, 2 + 10 * i);
            const from: [*]const u8 = @ptrFromInt(get64(tfd, 4 + 10 * i));
            std.debug.assert(len != 0 and (i != 0 or len <= 20));
            @memcpy(out[n..][0..len], from[0..len]);
            n += len;
        }
        return out[0..n];
    }

    fn commands(c: *Chip, until: u8) void {
        const info: *const [1792]u8 = @ptrFromInt(c.context);
        while (c.commands_done != until) {
            const tfds: [*]const [256]u8 = @ptrFromInt(get64(info, 48));
            var buf: [2048]u8 = undefined;
            const b = gather(&tfds[c.commands_done], &buf);
            std.debug.assert(b.len == 8 + @as(usize, get16(b, 4)) and b[2] == c.commands_done and b[3] == 0);
            c.commands_done +%= 1;
            c.command(b[1], b[0], b[2], b[8..]);
        }
    }

    fn command(c: *Chip, group: u8, op: u8, index: u8, b: []const u8) void {
        const id = @as(u16, group) << 8 | op;
        c.log[c.log_len] = id;
        c.log_len += 1;
        if (c.mute == id) return;
        if (c.refuse == id) return c.packet(group | 0x40, op, index, 0, &.{ 0, 0, 0, 0 });
        var out: [600]u8 = @splat(0);
        var n: usize = 4;
        const Want = struct { u16, usize };
        const size = for ([_]Want{
            .{ 0x203, 4 },  .{ 0xc00, 4 },   .{ 0xc02, 4 },    .{ 0x198, 4 },  .{ 0x19b, 8 },
            .{ 0x201, 8 },  .{ 0x1ee, 32 },  .{ 0x404, 20 },   .{ 0x177, 4 },  .{ 0x1c8, 28 },
            .{ 0x10c, 12 }, .{ 0x1d2, 60 },  .{ 0x10d, 1940 }, .{ 0x10e, 8 },  .{ 0x108, 32 },
            .{ 0x508, 32 }, .{ 0x128, 148 }, .{ 0x12b, 28 },   .{ 0x118, 48 }, .{ 0x517, 36 },
            .{ 0x305, 24 }, .{ 0x1d1, 92 },  .{ 0x1d0, 12 },   .{ 0x1a9, 40 }, .{ 0x50f, 28 },
            .{ 0x518, 80 }, .{ 0x11e, 8 },   .{ 0x119, 4 },
        }) |w| {
            if (w[0] == id) break w[1];
        } else std.debug.panic("unknown command {x}", .{id});
        if (b.len != size) std.debug.panic("command {x}: {d} bytes, not {d}", .{ id, b.len, size });
        const adding = b.len >= 8 and get32(b, 4) == 1;
        const removing = b.len >= 8 and get32(b, 4) == 3;
        switch (id) {
            0x203 => std.debug.assert(get32(b, 0) == 2),
            0x201 => std.debug.assert(get32(b, 0) == 10 and get32(b, 4) == 12000),
            0xc02 => {
                put32(&out, 8, 3);
                put32(&out, 20, 1);
                put32(&out, 24, 110);
                for (0..51) |i| put32(&out, 28 + 4 * i, if (i < 13 or (i >= 14 and i < 22)) 9 else 0);
                n = 468;
            },
            0x1c8 => {
                put32(&out, 16, 51);
                for (0..51) |i| put32(&out, 20 + 4 * i, if (i < 11 or (i >= 14 and i < 18)) 9 else 0);
                n = 20 + 4 * 51;
            },
            0x10d => {
                c.scan_count = b[45];
                // Nothing to probe for: it must be told to listen.
                std.debug.assert((get32(b, 48) & 1 != 0) != (get16(b, 8) & 0x800 != 0));
                for (0..c.scan_count) |i| {
                    c.scan_channels[i] = b[48 + 8 * i + 4];
                    std.debug.assert(b[48 + 8 * i + 5] == @intFromBool(c.scan_channels[i] <= 14));
                }
            },
            0x108 => {
                if (adding) {
                    std.debug.assert(c.phy == 0 and b[12] == @intFromBool(b[8] <= 14));
                    c.phy = b[8];
                } else if (removing) {
                    std.debug.assert(c.phy != 0 and !c.mac and !c.binding);
                    c.phy = 0;
                }
            },
            0x128 => {
                if (adding) {
                    std.debug.assert(!c.mac);
                    c.mac = true;
                } else if (removing) {
                    std.debug.assert(c.mac and !c.binding and !c.station);
                    c.mac = false;
                    c.associated = false;
                } else {
                    std.debug.assert(c.mac and c.station);
                    c.qos_flags = get32(b, 56);
                    c.associated = get32(b, 136) != 0;
                    if (!c.associated) std.debug.assert(!c.gathering and get32(b, 100) == 0);
                }
            },
            0x12b => {
                std.debug.assert(c.mac and c.phy != 0 and c.binding != adding);
                c.binding = adding;
            },
            0x118 => {
                std.debug.assert(c.binding and c.station == (b[0] == 1));
                std.debug.assert(get16(b, 2) == 0xffff or get32(b, 24) & 1 << 12 != 0); // aggregates in no class
                c.station = true;
                if (get32(b, 24) & 1 << 12 == 0) c.station_flags = get32(b, 20);
                std.debug.assert(get32(b, 20) & ~get32(b, 24) == 0);
                put32(&out, 0, 1);
            },
            0x517 => {
                std.debug.assert(c.station);
                const which: usize = switch (b[8]) {
                    15 => 0,
                    0 => 1,
                    else => unreachable,
                };
                const q = &c.queues[which];
                std.debug.assert(q.on == (get32(b, 0) == 1));
                q.on = !q.on;
                if (q.on) {
                    std.debug.assert(get32(b, 16) == 5);
                    q.byte_counts = get64(b, 20);
                    q.tfds = get64(b, 28);
                    std.debug.assert(q.byte_counts != c.queues[1 - which].byte_counts and q.tfds != c.queues[1 - which].tfds);
                }
                put16(&out, 0, @intCast(which + 1));
                put16(&out, 4, @truncate(q.done & 255));
                n = 8;
            },
            0x1d1 => c.gathering = switch (get32(b, 0)) {
                1 => true,
                3 => false,
                else => unreachable,
            },
            0x119 => {
                std.debug.assert(c.station and !c.queues[0].on and !c.queues[1].on and c.pairwise == null and !c.associated);
                c.station = false;
            },
            0x305 => if (get32(b, 4) == 1) {
                c.packet(group, op, index, 0, out[0..4]);
                var p: [16]u8 = @splat(0);
                put32(&p, 4, 1);
                put32(&p, 8, 1);
                return c.notice(3, 0xfb, &p);
            },
            0x518 => {
                std.debug.assert(c.station and get32(b, 4) == 1);
                const key: ?[16]u8 = if (get32(b, 0) == 1) b[16..32].* else null;
                const multicast = get32(b, 12) & 0x40 != 0;
                const place = if (multicast) &c.group[b[8]] else &c.pairwise;
                std.debug.assert((place.* == null) == (key != null));
                place.* = key;
            },
            0x50f => c.rates = b[0..28].*,
            else => {},
        }
        c.packet(group, op, index, 0, out[0..n]);
        if (id == 0x10e) c.scanDone();
        if (id == 0xc00) c.notice(0, 0x04, &.{ 0, 0, 0, 0 });
    }

    pub fn scanDone(c: *Chip) void {
        const b: [16]u8 = @splat(0);
        c.notice(1, 0x0f, &b);
    }

    fn frames(c: *Chip, queue: u32, until: u8) void {
        const q = &c.queues[queue - 1];
        std.debug.assert(q.on);
        if (c.stuck) return;
        while (q.done & 255 != until) {
            const tfds: [*]const [256]u8 = @ptrFromInt(q.tfds);
            var buf: [2048]u8 = undefined;
            const b = gather(&tfds[q.done & 255], &buf);
            const len = get16(b, 4);
            const class = queue == 2;
            const hl: usize = if (class) 26 else 24;
            const pad: usize = if (class) 2 else 0;
            std.debug.assert(b[0] == 0x1c and b[2] == q.done & 255 and b[3] == queue and b.len == 24 + pad + len);
            std.debug.assert(class == (b[24] & 0x8c == 0x88) and get16(b, 6) == @as(u16, if (class) 0x2d00 else 0x0c00));
            const counts: [*]const u16 = @ptrFromInt(q.byte_counts);
            std.debug.assert(counts[q.done & 255] == (len + 3) / 4);
            const own_rate = get32(b, 8) & 1 != 0;
            const encrypt = get32(b, 8) & 2 == 0;
            std.debug.assert(own_rate == (get32(b, 20) != 0));
            if (own_rate) std.debug.assert(get32(b, 20) == @as(u32, if (c.phy > 14) 0x4100 else 0x4000));
            std.debug.assert(encrypt == (b[25] & 0x40 != 0));
            if (encrypt) std.debug.assert(c.pairwise != null);
            q.done = (q.done + 1) & 4095;
            var r: [48]u8 = @splat(0);
            r[0] = 1;
            put16(&r, 36, @intCast(queue));
            r[40] = 1;
            put32(&r, 44, q.done);
            if (c.joins and class) {
                r[0] = 2; // (says nothing of the queue)
                c.packet(1, 0x1c, b[2], @intCast(queue), &r);
                var several: [40]u8 = @splat(0);
                several[28] = 1;
                put16(&several, 32, @intCast(queue));
                put16(&several, 34, @intCast(q.done));
                c.notice(1, 0xc5, &several);
            } else c.packet(1, 0x1c, b[2], @intCast(queue), &r);
            if (c.sent) |f| f(b[24..][0..hl], b[24 + hl + pad ..], encrypt);
        }
    }
};
