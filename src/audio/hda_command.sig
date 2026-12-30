//! Codec commands on an HD Audio controller, both ways the specification
//! (1.0a) has: the Immediate Command registers (optional there, and gone from
//! some newer controllers) and the command and response rings, CORB and RIRB.
//! One command at a time, polled. `Bus` is the controller's registers
//! (read8, write8, read16, write16, read32, write32 by offset), delayUs and
//! barrier; the rings are in one page of the caller's.

const std = @import("std");

pub const RING_BYTES = 4096;
const RESPONSES = 2048; // (where the RIRB starts in the page)
const WAIT_US = 10_000;

pub const Way = enum { immediate, rings };

pub fn Commands(comptime Bus: type) type {
    return struct {
        bus: Bus,
        way: Way = .immediate,
        page: [*]volatile u32 = undefined,
        corb_mask: u16 = 0,
        rirb_mask: u16 = 0,
        read: u16 = 0,

        const Self = @This();

        pub fn send(s: *Self, codec: u32, nid: u32, verb: u32) ?u32 {
            const word = (codec << 28) | (nid << 20) | verb;
            return switch (s.way) {
                .immediate => s.immediate(word),
                .rings => s.ring(codec, word),
            };
        }

        fn immediate(s: *Self, word: u32) ?u32 {
            const b = &s.bus;
            for (0..WAIT_US) |_| {
                if (b.read16(0x68) & 1 == 0) break;
                b.delayUs(1);
            }
            b.write32(0x60, word);
            b.write16(0x68, 2); // (clear a stale result)
            b.write16(0x68, 1); // send
            for (0..WAIT_US) |_| {
                if (b.read16(0x68) & 3 == 2) {
                    b.write16(0x68, 2);
                    return b.read32(0x64);
                }
                b.delayUs(1);
            }
            return null;
        }

        /// Start the rings in `page` (4096 bytes, `physical` as the
        /// controller sees it). False: this controller will not run them.
        pub fn startRings(s: *Self, page: [*]volatile u32, physical: u64) bool {
            const b = &s.bus;
            s.stopRings();
            s.page = page;
            for (0..RING_BYTES / 4) |i| page[i] = 0;
            b.barrier();
            const corb = size(b.read8(0x4E));
            const rirb = size(b.read8(0x5E));
            b.write8(0x4E, (b.read8(0x4E) & 0xFC) | corb.code);
            b.write8(0x5E, (b.read8(0x5E) & 0xFC) | rirb.code);
            s.corb_mask = corb.entries - 1;
            s.rirb_mask = rirb.entries - 1;
            b.write32(0x40, @truncate(physical));
            b.write32(0x44, @truncate(physical >> 32));
            b.write32(0x50, @truncate(physical + RESPONSES));
            b.write32(0x54, @truncate((physical + RESPONSES) >> 32));
            // The read pointer's reset is a handshake (a few controllers
            // never show the bit: carry on, the first command tells).
            b.write16(0x48, 0);
            b.write16(0x4A, 0x8000);
            _ = s.wait16(0x4A, 0x8000, 0x8000);
            b.write16(0x4A, 0);
            if (!s.wait16(0x4A, 0x8000, 0)) return false;
            b.write16(0x58, 0x8000);
            b.write16(0x5A, 1); // an answer at a time
            b.write8(0x5D, 5);
            s.read = 0;
            b.write8(0x5C, 2);
            b.write8(0x4C, 2);
            s.way = .rings;
            return true;
        }

        pub fn stopRings(s: *Self) void {
            const b = &s.bus;
            b.write8(0x4C, 0);
            b.write8(0x5C, 0);
            for (0..1000) |_| {
                if ((b.read8(0x4C) | b.read8(0x5C)) & 2 == 0) break;
                b.delayUs(1);
            }
            s.way = .immediate;
        }

        fn ring(s: *Self, codec: u32, word: u32) ?u32 {
            const b = &s.bus;
            s.drain(); // (a late answer is not this command's)
            const at = (b.read16(0x48) + 1) & s.corb_mask;
            s.page[at] = word;
            b.barrier();
            b.write16(0x48, at);
            for (0..WAIT_US) |_| {
                while (s.next()) |a| {
                    // (bit 4: the codec spoke up by itself)
                    if (a.from & 0x10 == 0 and a.from & 0xF == codec) return a.value;
                }
                b.delayUs(1);
            }
            return null;
        }

        const Answer = struct { value: u32, from: u32 };

        fn next(s: *Self) ?Answer {
            if (s.bus.read16(0x58) & s.rirb_mask == s.read) return null;
            s.bus.barrier();
            s.read = (s.read + 1) & s.rirb_mask;
            const i = RESPONSES / 4 + @as(usize, s.read) * 2;
            const a: Answer = .{ .value = s.page[i], .from = s.page[i + 1] };
            s.bus.write8(0x5D, 5); // (some hold the next answer back until this)
            return a;
        }

        fn drain(s: *Self) void {
            for (0..256) |_| _ = s.next() orelse return;
        }

        fn wait16(s: *Self, at: u16, mask: u16, want: u16) bool {
            for (0..1000) |_| {
                if (s.bus.read16(at) & mask == want) return true;
                s.bus.delayUs(1);
            }
            return false;
        }
    };
}

/// The largest ring a size register's capability bits (4-6) offer.
fn size(reg: u8) struct { entries: u16, code: u8 } {
    if (reg & 0x40 != 0) return .{ .entries = 256, .code = 2 };
    if (reg & 0x20 != 0) return .{ .entries = 16, .code = 1 };
    if (reg & 0x10 != 0) return .{ .entries = 2, .code = 0 };
    return .{ .entries = 256, .code = 2 }; // (none said: the usual)
}

// ── Tests: a controller by the specification's register descriptions ────────

const Fake = struct {
    regs: [0x80]u8 = [_]u8{0} ** 0x80,
    page: *[1024]u32,
    has_immediate: bool = true,
    has_rings: bool = true,
    mute: bool = false,
    chatter: bool = false, // an unsolicited answer before each real one
    corb_rp: u16 = 0,
    rirb_wp: u16 = 0,
    us: u64 = 0,

    fn get(f: *Fake, comptime T: type, at: usize) T {
        return std.mem.readInt(T, f.regs[at..][0..@sizeOf(T)], .little);
    }
    fn put(f: *Fake, comptime T: type, at: usize, v: T) void {
        std.mem.writeInt(T, f.regs[at..][0..@sizeOf(T)], v, .little);
    }
    fn answer(word: u32) u32 {
        return word ^ 0xA5A5_0000;
    }
    fn entries(reg: u8) u16 {
        return switch (reg & 3) {
            0 => 2,
            1 => 16,
            2 => 256,
            else => unreachable,
        };
    }
    fn respond(f: *Fake, value: u32, from: u32) void {
        f.rirb_wp = (f.rirb_wp + 1) % entries(f.regs[0x5E]);
        const at = (f.get(u32, 0x50) - f.get(u32, 0x40)) / 4 + @as(usize, f.rirb_wp) * 2;
        f.page[at] = value;
        f.page[at + 1] = from;
        f.regs[0x5D] |= 1;
    }
    fn run(f: *Fake) void {
        if (!f.has_rings or f.mute or f.regs[0x4C] & 2 == 0 or f.regs[0x5C] & 2 == 0) return;
        while (f.corb_rp != f.get(u16, 0x48) and f.regs[0x5D] & 1 == 0) {
            f.corb_rp = (f.corb_rp + 1) % entries(f.regs[0x4E]);
            const word = f.page[f.corb_rp];
            if (f.chatter) f.respond(0xDEAD, 0x10 | (word >> 28));
            f.respond(answer(word), word >> 28);
        }
    }
};

const FakeBus = struct {
    f: *Fake,

    pub fn read8(b: *FakeBus, at: u16) u8 {
        return b.f.regs[at];
    }
    pub fn write8(b: *FakeBus, at: u16, v: u8) void {
        const f = b.f;
        switch (at) {
            0x4E, 0x5E => {
                std.debug.assert(f.regs[0x4C] & 2 == 0 and f.regs[0x5C] & 2 == 0); // (only while stopped)
                std.debug.assert(f.regs[at] & (@as(u8, 0x10) << @intCast(v & 3)) != 0); // a size it has
                f.regs[at] = (f.regs[at] & 0xF0) | (v & 3);
            },
            0x5D => { // write 1 to clear
                f.regs[at] &= ~v;
                f.run();
            },
            0x4C, 0x5C => {
                f.regs[at] = v;
                f.run();
            },
            else => unreachable,
        }
    }
    pub fn read16(b: *FakeBus, at: u16) u16 {
        return switch (at) {
            0x4A => (b.f.get(u16, 0x4A) & 0x8000) | b.f.corb_rp,
            0x58 => b.f.rirb_wp,
            else => b.f.get(u16, at),
        };
    }
    pub fn write16(b: *FakeBus, at: u16, v: u16) void {
        const f = b.f;
        switch (at) {
            0x4A => {
                std.debug.assert(f.regs[0x4C] & 2 == 0);
                f.put(u16, at, v & 0x8000);
                if (v & 0x8000 != 0) f.corb_rp = 0;
            },
            0x58 => {
                std.debug.assert(f.regs[0x5C] & 2 == 0 and v == 0x8000);
                f.rirb_wp = 0;
            },
            0x68 => {
                if (v & 2 != 0) f.regs[0x68] &= ~@as(u8, 2);
                if (v & 1 != 0) {
                    f.regs[0x68] |= 1;
                    if (f.has_immediate) {
                        f.put(u32, 0x64, Fake.answer(f.get(u32, 0x60)));
                        f.regs[0x68] = 2;
                    }
                }
            },
            else => {
                f.put(u16, at, v);
                f.run();
            },
        }
    }
    pub fn read32(b: *FakeBus, at: u16) u32 {
        return b.f.get(u32, at);
    }
    pub fn write32(b: *FakeBus, at: u16, v: u32) void {
        if (at >= 0x40 and at < 0x58) std.debug.assert(b.f.regs[0x4C] & 2 == 0 and v & 0x7F & ~@as(u32, if (at & 4 != 0) 0x7F else 0) == 0);
        b.f.put(u32, at, v);
    }
    pub fn delayUs(b: *FakeBus, us: u64) void {
        b.f.us += us;
    }
    pub fn barrier(_: *FakeBus) void {}
};

fn check(cmd: *Commands(FakeBus), n: usize) !void {
    for (0..n) |i| {
        const verb: u32 = @intCast(0xF0000 + i % 0x100);
        try std.testing.expectEqual(Fake.answer((2 << 28) | (0x17 << 20) | verb), cmd.send(2, 0x17, verb).?);
    }
}

test "both ways answer, round the rings and past them, at every ring size" {
    for ([_]u8{ 0x40, 0x20, 0x10, 0x70 }) |caps| {
        var page: [1024]u32 = undefined;
        var f: Fake = .{ .page = &page };
        f.regs[0x4E] = caps;
        f.regs[0x5E] = caps;
        var cmd: Commands(FakeBus) = .{ .bus = .{ .f = &f } };
        try check(&cmd, 3);
        try std.testing.expect(cmd.startRings(&page, 0x1234_5000));
        try check(&cmd, 700);
        // Started again, as after a controller reset.
        try std.testing.expect(cmd.startRings(&page, 0x1234_5000));
        try check(&cmd, 3);
    }
}

test "a codec that speaks up by itself is not taken for the answer" {
    var page: [1024]u32 = undefined;
    var f: Fake = .{ .page = &page, .chatter = true };
    f.regs[0x4E] = 0x40;
    f.regs[0x5E] = 0x40;
    var cmd: Commands(FakeBus) = .{ .bus = .{ .f = &f } };
    try std.testing.expect(cmd.startRings(&page, 0x1234_5000));
    try check(&cmd, 300);
}

test "no answer ends in null, in bounded time, either way" {
    var page: [1024]u32 = undefined;
    var f: Fake = .{ .page = &page, .has_immediate = false, .mute = true };
    f.regs[0x4E] = 0x40;
    f.regs[0x5E] = 0x40;
    var cmd: Commands(FakeBus) = .{ .bus = .{ .f = &f } };
    try std.testing.expect(cmd.send(0, 0, 0xF0000) == null);
    try std.testing.expect(cmd.startRings(&page, 0x1234_5000));
    try std.testing.expect(cmd.send(0, 0, 0xF0000) == null);
    try std.testing.expect(f.us <= 4 * WAIT_US);
}
