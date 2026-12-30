//! A pretend RTS522A with an SD card in its slot, for tests. It is written
//! from FreeBSD's register list and the SD specification, not from the driver:
//! it works out the card's clock from the clock registers, runs the lists the
//! driver leaves in memory, and holds the card to the specification's states,
//! response types, clock limits and bus widths. The first thing done wrong
//! stays in `wrong`.
const std = @import("std");

pub const Chip = struct {
    const BUS: u32 = 0x7a5c_0000;
    pub const ram_bytes = 17 * 4096;

    ram: []align(4096) u8,
    disk: []u8,
    card: Card = .{},
    inserted: bool = false,
    wrong: ?[]const u8 = null,
    detail: u32 = 0,

    now: u64 = 1_000,
    regs: [0x600]u8 = @splat(0), // 0xfa00..0xffff
    phy: [32]u16 = @splat(0xffff),
    window: u32 = 0,
    pending: u32 = 0,
    enabled: u32 = 0,
    list_at: u32 = 0,
    data_at: u32 = 0,
    list: [256]u32 = undefined,
    list_len: usize = 0,
    waiting_dma: bool = false,
    power_since: u64 = 0,
    toggle_since: u64 = 0,
    clocks_given: bool = false,
    ppbuf_index: usize = 0,
    vendor1: u32 = 0,
    vendor2: u32 = 0,

    // What goes wrong, on request.
    /// Every register reads all ones (the function fell off the bus).
    dead: bool = false,
    /// So many of the next data transfers arrive damaged.
    damage: u32 = 0,
    /// Data is damaged at card clocks above this.
    max_good_hz: u32 = std.math.maxInt(u32),
    /// Lists start and never end.
    hang: bool = false,
    /// The card leaves in the middle of the transfer after so many.
    leave_after: ?u32 = null,
    transfers: u32 = 0,
    writes: u32 = 0,
    write_protected: bool = false,

    pub const Card = struct {
        pub const State = enum(u4) { idle, ready, ident, standby, transfer, sending, receiving, programming, disconnected, off = 15 };
        state: State = .off,
        version2: bool = true,
        high_capacity: bool = true,
        /// Knows CMD6 and high speed.
        switches: bool = true,
        locked: bool = false,
        mmc: bool = false,
        sectors: u64 = 15523840,
        csd: [4]u32 = .{ 0x400e0032, 0x5b590000, 0x3b377f80, 0x0a400000 },
        starts_after: u32 = 3,
        asked: u32 = 0,
        app: bool = false,
        wide: bool = false,
        high_speed: bool = false,
        rca: u16 = 0,
        block_len: u32 = 512,
        write_at: u64 = 0,
        write_many: bool = false,
        busy_until: u64 = 0,
        errors: u32 = 0,
        /// It answers a write with an error in its next status.
        fail_writes: u32 = 0,
    };

    pub fn memory(self: *Chip) @import("rtsx_pcr.sig").Memory {
        const a = @intFromPtr(self.ram.ptr);
        return .{ .commands = a, .data = a + 4096, .bus = BUS -% a };
    }

    fn bad(self: *Chip, why: []const u8, detail: u32) void {
        if (self.wrong != null) return;
        self.wrong = why;
        self.detail = detail;
    }

    pub fn r(self: *Chip, at: u16) *u8 {
        if (at < 0xfa00) {
            self.bad("register below the chip's", at);
            return &self.regs[0];
        }
        return &self.regs[at - 0xfa00];
    }

    pub fn insert(self: *Chip) void {
        self.inserted = true;
        self.pending |= 1 << 25;
        self.card.state = .off;
    }
    pub fn eject(self: *Chip) void {
        self.inserted = false;
        self.pending |= 1 << 25;
        self.card.state = .off;
    }

    // ── Io ──────────────────────────────────────────────────────────────

    pub fn nowUs(self: *Chip) u64 {
        self.now += 1;
        return self.now;
    }
    pub fn delay(self: *Chip, us: u64) void {
        self.now += us;
        self.power_check();
    }
    pub fn relax(self: *Chip) void {
        self.now += 5;
    }
    pub fn barrier(_: *Chip) void {}
    pub fn config32(self: *Chip, at: u32) u32 {
        return switch (at) {
            0x724 => self.vendor1,
            0x814 => self.vendor2,
            else => blk: {
                self.bad("unknown config register", at);
                break :blk 0;
            },
        };
    }

    pub fn read32(self: *Chip, at: u32) u32 {
        self.now += 1;
        if (self.dead) return 0xffffffff;
        return switch (at) {
            0x00 => self.list_at,
            0x08 => self.data_at,
            0x10 => self.window,
            0x14 => (self.pending & (self.enabled | 0xffff)) | (if (self.inserted) @as(u32, 1 << 16) else 0) | (if (self.write_protected) @as(u32, 1 << 19) else 0),
            0x18 => self.enabled,
            else => blk: {
                self.bad("unknown register read", at);
                break :blk 0;
            },
        };
    }

    pub fn write32(self: *Chip, at: u32, v: u32) void {
        self.now += 1;
        if (self.dead) return;
        switch (at) {
            0x00 => {
                if (v & 3 != 0) self.bad("list address not aligned", v);
                self.list_at = v;
            },
            0x04 => {
                if (v & (1 << 28) != 0) {
                    self.waiting_dma = false;
                    return;
                }
                if (v >> 30 != 3) return self.bad("list started without the answer bit", v);
                const bytes = v & 0xffffff;
                if (bytes == 0 or bytes > 1024 or bytes % 4 != 0) return self.bad("list length", bytes);
                if (self.pending & ((1 << 29) | (1 << 28)) != 0) self.bad("list started over an unread result", self.pending);
                self.list_len = bytes / 4;
                const src: [*]const u32 = @ptrCast(@alignCast(self.bytesAt(self.list_at)));
                @memcpy(self.list[0..self.list_len], src[0..self.list_len]);
                self.waiting_dma = false;
                for (self.list[0..self.list_len]) |e| if (e >> 30 == 1 and (e >> 16) & 0x3fff == 0x3e2c and e & 0x101 == 0x101) {
                    self.waiting_dma = true;
                };
                if (!self.waiting_dma) self.execute(0, false);
            },
            0x08 => {
                if (v & 3 != 0) self.bad("data address not aligned", v);
                self.data_at = v;
            },
            0x0c => {
                if (v & (1 << 28) != 0) return;
                if (v >> 31 == 0) return self.bad("DMA control without the start bit", v);
                if (!self.waiting_dma) return self.bad("DMA started without its list", v);
                self.waiting_dma = false;
                self.execute(v & 0xffffff, v & (1 << 29) != 0);
            },
            0x10 => self.byteAccess(v),
            0x14 => {
                if (self.r(0xfe72).* & 2 != 0) return; // (cleared by reading, still)
                self.pending &= ~v;
            },
            0x18 => self.enabled = v,
            else => self.bad("unknown register write", at),
        }
    }

    /// The driver's memory as the chip addresses it.
    fn bytesAt(self: *Chip, low: u32) [*]u8 {
        const off = low -% BUS;
        if (off >= self.ram.len) {
            self.bad("address outside the driver's memory", low);
            return self.ram.ptr;
        }
        return self.ram.ptr + off;
    }

    fn byteAccess(self: *Chip, v: u32) void {
        if (v >> 31 == 0) return self.bad("register window without the start bit", v);
        const a: u16 = @intCast(((v >> 16) & 0x3fff) | 0xc000);
        if (v & (1 << 30) == 0) {
            self.window = self.load(a);
            return;
        }
        self.store(a, @truncate(v >> 8), @truncate(v));
        self.window = v & 0xff;
    }

    fn load(self: *Chip, a: u16) u8 {
        return switch (a) {
            0xfe90 => 1, // version B
            0xfe3c => self.r(a).* & 0x7f, // (the PHY is quick)
            else => self.r(a).*,
        };
    }

    fn store(self: *Chip, a: u16, mask: u8, value: u8) void {
        const p = self.r(a);
        const before = p.*;
        p.* = (before & ~mask) | (value & mask);
        switch (a) {
            0xfe3c => if (p.* == 0x81) {
                self.phy[self.r(0xfe3f).* & 31] = (@as(u16, self.r(0xfe3e).*) << 8) | self.r(0xfe3d).*;
            } else self.bad("PHY control", p.*),
            // The clock may only change with the switch-over bit set.
            0xfc0f, 0xfc03 => if (before != p.* and self.r(0xfc02).* & 1 == 0 and self.r(0xfd69).* & 4 != 0) self.bad("clock changed under the card", a),
            0xfd50 => if (before & 3 == 3 and p.* & 3 == 0) {
                self.bad("card power without the partial stage", a);
            } else if (before & 3 == 3 and p.* & 3 == 1) {
                self.power_since = self.now;
            } else if (before & 3 == 1 and p.* & 3 == 0) {
                if (self.now - self.power_since < 5_000) self.bad("card power too fast", @intCast(self.now - self.power_since));
            },
            0xfda5 => {
                if (before & 0x80 == 0 and p.* & 0x80 != 0) self.toggle_since = self.now;
                if (before & 0x80 != 0 and p.* & 0x80 == 0 and self.hz() > 0) {
                    if ((self.now - self.toggle_since) * self.hz() / 1_000_000 >= 74) self.clocks_given = true;
                }
            },
            else => {},
        }
        self.power_check();
    }

    fn power_check(self: *Chip) void {
        const on = self.r(0xfd50).* & 3 == 0 and self.r(0xfe75).* & 6 == 6;
        if (!on) {
            self.card.state = .off;
            self.clocks_given = false;
        } else if (self.card.state == .off and self.inserted) {
            const c = &self.card;
            c.state = .idle;
            c.wide = false;
            c.high_speed = false;
            c.rca = 0;
            c.app = false;
            c.errors = 0;
            c.asked = 0;
        }
    }

    /// The card's clock as the registers make it.
    pub fn hz(self: *Chip) u32 {
        if (self.r(0xfc00).* & 1 != 0 or self.r(0xfc11).* & 0x80 == 0 or self.r(0xfd69).* & 4 == 0 or self.r(0xfc02).* & 1 != 0) return 0;
        const n: u32 = self.r(0xfc0f).*;
        const div: u32 = self.r(0xfc03).* >> 4;
        if (n < 80 or n > 208 or div < 1 or div > 4) {
            self.bad("clock generator out of range", (n << 8) | div);
            return 0;
        }
        const core = ((n + 2) * 1_000_000) >> @intCast(div - 1);
        // (SD 2.0 mode: half the generator)
        const card = if (self.r(0xfda0).* & 0x0c == 0) core / 2 else core;
        return switch (self.r(0xfda0).* >> 6) {
            0 => card,
            2 => core / 128,
            else => core / 256,
        };
    }

    // ── A list ──────────────────────────────────────────────────────────

    fn finish(self: *Chip, ok: bool) void {
        self.pending |= if (ok) 1 << 29 else 1 << 28;
    }

    fn execute(self: *Chip, dma_len: u32, dma_read: bool) void {
        if (self.hang) return;
        const out = self.bytesAt(self.list_at);
        var answered: usize = 0;
        for (self.list[0..self.list_len]) |e| {
            const a: u16 = @intCast(((e >> 16) & 0x3fff) | 0xc000);
            const mask: u8 = @truncate(e >> 8);
            const value: u8 = @truncate(e);
            switch (e >> 30) {
                0 => {
                    out[answered] = self.load(a);
                    answered += 1;
                },
                1 => {
                    self.store(a, mask, value);
                    if (a == 0xfdb3) {
                        self.r(0xfda3).* = 0;
                        self.transfers += 1;
                        if (self.leave_after) |n| if (self.transfers > n) self.eject();
                        self.transfer(value, dma_len, dma_read) catch |err| {
                            if (err == error.Crc) self.r(0xfda3).* = 0x40;
                            self.r(0xfdb3).* = 0x50;
                            return self.finish(false);
                        };
                        self.r(0xfdb3).* = 0x60; // ended, idle
                    }
                },
                2 => {
                    const v = self.load(a);
                    out[answered] = v;
                    answered += 1;
                    if (v & mask != value) return self.finish(false);
                },
                else => return self.bad("unknown list operation", e),
            }
        }
        self.finish(true);
    }

    const Trouble = error{ Crc, Silent };

    fn lineCheck(self: *Chip, data: bool) Trouble!void {
        const f = self.hz();
        if (self.r(0xfd55).* & 4 == 0 or self.r(0xfd5c).* & 7 != 2 or self.r(0xfd52).* & 0xf != 4) self.bad("slot not set up for SD", 0);
        if (self.r(0xfd61).* != 0xaa or self.r(0xfd62).* != 0xe9) self.bad("pull-ups", self.r(0xfd62).*);
        if (self.phy[8] != 0x57e4) self.bad("line voltage", self.phy[8]);
        if (f == 0) return error.Silent;
        const c = &self.card;
        const limit: u32 = switch (c.state) {
            .idle, .ready, .ident => 400_000,
            else => if (c.high_speed) 50_000_000 else 25_000_000,
        };
        if (f > limit) self.bad("clock too fast for the card", f);
        if (f < 100_000) self.bad("clock too slow", f);
        const early = self.r(0xfda8).* & 0x10 != 0 and self.r(0xfda7).* & 0x08 != 0;
        if (early != ((c.high_speed and f > 25_000_000) or (early and c.high_speed))) self.bad("sample point not the card's timing", f);
        if (data) {
            if (@as(u8, if (c.wide) 1 else 0) != self.r(0xfda0).* & 3) return error.Crc;
            if (self.damage > 0) {
                self.damage -= 1;
                return error.Crc;
            }
            if (f > self.max_good_hz) return error.Crc;
        }
    }

    fn transfer(self: *Chip, mode: u8, dma_len: u32, dma_read: bool) Trouble!void {
        if (!self.inserted) return error.Silent;
        const blocks = (@as(u32, self.r(0xfdb2).*) << 8) | self.r(0xfdb1).*;
        const bytes = (@as(u32, self.r(0xfdb0).*) << 8) | self.r(0xfdaf).*;
        const cfg2 = self.r(0xfda1).*;
        const c = &self.card;
        switch (mode) {
            0x88 => { // command and response
                if (self.r(0xfd5b).* & 1 == 0) self.bad("a response into the ring buffer", 0);
                try self.lineCheck(false);
                var answer: [17]u8 = undefined;
                const kind = try self.obey(&answer);
                if (kind != cfg2) self.bad("response type", (@as(u32, self.index()) << 16) | (@as(u32, cfg2) << 8) | kind);
                if (kind == 0x02) @memcpy(self.regs[0..16], answer[0..16]) else if (kind != 0x04) {
                    for (0..5) |i| self.r(@intCast(0xfda9 + i)).* = answer[i];
                }
            },
            0x8c => { // command, response, one short block into the small buffer
                if (cfg2 != 0x01) self.bad("read settings", cfg2);
                if (blocks != 1 or bytes == 0 or bytes > 512) self.bad("short read size", (blocks << 16) | bytes);
                try self.lineCheck(false);
                var answer: [17]u8 = undefined;
                const app = c.app;
                const i = self.index();
                const from = self.argument();
                _ = try self.obey(&answer);
                try self.lineCheck(true);
                const buf = self.regs[0..512];
                @memset(buf, 0);
                if (app and i == 51) {
                    if (bytes != 8) return error.Crc;
                    buf[0] = if (c.switches) 2 else 0;
                    buf[1] = 0x05;
                } else if (i == 6) {
                    if (bytes != 64) return error.Crc;
                    if (from & 0xffff00 != 0xffff00) self.bad("switches other functions", from);
                    buf[13] = 0x03;
                    buf[16] = @truncate(from & 0xf);
                    if (from >> 31 != 0) c.high_speed = from & 0xf == 1;
                } else if (i == 17) {
                    if (bytes != 512) return error.Crc;
                    try self.fetch(self.sectorOf(from), buf);
                } else self.bad("a short read of what?", i);
                c.state = .transfer;
            },
            0x8d => { // command, response, blocks, CMD12
                if (cfg2 != 0x01) self.bad("read settings", cfg2);
                try self.dmaCheck(blocks, bytes, dma_len, true, dma_read);
                if (self.index() != 18) self.bad("many blocks without CMD18", self.index());
                try self.lineCheck(false);
                var answer: [17]u8 = undefined;
                const from = self.sectorOf(self.argument());
                _ = try self.obey(&answer);
                try self.lineCheck(true);
                const out = self.bytesAt(self.data_at);
                for (0..blocks) |i| try self.fetch(from + i, out[i * 512 ..][0..512]);
                c.state = .transfer;
            },
            0x81 => { // blocks to a card that waits for them
                if (c.state != .receiving) {
                    self.bad("data to a card that expects none", @backingInt(c.state));
                    return error.Silent;
                }
                if (self.r(0xfd5b).* & 1 == 0) {
                    if (cfg2 != 0x84) self.bad("write settings", cfg2);
                    try self.dmaCheck(blocks, bytes, dma_len, false, dma_read);
                    if (!c.write_many) self.bad("many blocks after CMD24", blocks);
                } else {
                    if (cfg2 != 0) self.bad("write settings", cfg2);
                    if (blocks != 1 or bytes != 512 or c.write_many) self.bad("short write size", (blocks << 16) | bytes);
                }
                try self.lineCheck(true);
                const src = if (self.r(0xfd5b).* & 1 == 0) self.bytesAt(self.data_at) else self.regs[0..512].ptr;
                if (c.fail_writes > 0) {
                    c.fail_writes -= 1;
                    c.errors |= 1 << 21;
                } else for (0..blocks) |i| {
                    const s = c.write_at + i;
                    if (s >= c.sectors) {
                        c.errors |= 1 << 31;
                        break;
                    }
                    self.writes += 1;
                    if ((s + 1) * 512 <= self.disk.len) @memcpy(self.disk[s * 512 ..][0..512], src[i * 512 ..][0..512]);
                }
                if (!c.write_many) c.state = .programming;
                c.busy_until = self.now + 3_000;
            },
            else => self.bad("transfer mode", mode),
        }
    }

    fn dmaCheck(self: *Chip, blocks: u32, bytes: u32, len: u32, want_read: bool, is_read: bool) Trouble!void {
        if (bytes != 512 or blocks == 0) self.bad("block size", bytes);
        if (blocks * 512 != len) self.bad("DMA length is not the blocks'", len);
        const count = (@as(u32, self.r(0xfe2b).*) << 24) | (@as(u32, self.r(0xfe2a).*) << 16) | (@as(u32, self.r(0xfe29).*) << 8) | self.r(0xfe28).*;
        if (count != len) self.bad("DMA count is not the length", count);
        const dir = self.r(0xfe2c).* & 2 != 0;
        if (dir != want_read or is_read != want_read) self.bad("DMA direction", 0);
        if (self.r(0xfe2c).* & 0x30 != 0x20) self.bad("DMA packet size", self.r(0xfe2c).*);
        if (self.r(0xfd5b).* & 1 != 0) self.bad("DMA from the small buffer", 0);
        self.r(0xfe2c).* &= ~@as(u8, 1);
    }

    fn fetch(self: *Chip, sector: u64, out: *[512]u8) Trouble!void {
        if (sector >= self.card.sectors) {
            self.card.errors |= 1 << 31;
            return error.Silent;
        }
        if ((sector + 1) * 512 <= self.disk.len) return @memcpy(out, self.disk[sector * 512 ..][0..512]);
        for (out, 0..) |*b, i| b.* = @truncate(sector *% 7 +% i);
    }

    fn sectorOf(self: *Chip, address: u32) u64 {
        if (self.card.high_capacity) return address;
        if (address % 512 != 0) self.bad("byte address not on a block", address);
        return address / 512;
    }
    fn index(self: *Chip) u6 {
        const v = self.r(0xfda9).*;
        if (v >> 6 != 1) self.bad("command without its start bits", v);
        return @truncate(v);
    }
    fn argument(self: *Chip) u32 {
        return (@as(u32, self.r(0xfdaa).*) << 24) | (@as(u32, self.r(0xfdab).*) << 16) | (@as(u32, self.r(0xfdac).*) << 8) | self.r(0xfdad).*;
    }

    // ── The card: SD Physical Layer, 4.7 and 4.9 ────────────────────────

    /// Obeys the command; its response in `out` and the response setting the
    /// specification asks for. Silent when a card would not answer.
    fn obey(self: *Chip, out: *[17]u8) Trouble!u8 {
        const c = &self.card;
        const i = self.index();
        const arg = self.argument();
        const app = c.app;
        c.app = false;
        if (c.state == .off) return error.Silent;
        if (!self.clocks_given) self.bad("command before the 74 clocks", i);
        if (c.state == .programming and self.now >= c.busy_until) c.state = .transfer;
        const was = c.state;
        const addressed = arg >> 16 == c.rca and c.rca != 0;
        var word: u32 = status(c);
        var kind: u8 = 0x01;
        if (app) switch (i) {
            41 => {
                if (c.mmc or c.state != .idle) return error.Silent;
                if (arg & 0x00ff8000 == 0) self.bad("no voltage offered", arg);
                if (arg & (1 << 30) != 0 and !c.version2) self.bad("high capacity offered to an old card", arg);
                c.asked += 1;
                word = 0x00ff8000;
                if (c.asked > c.starts_after and (!c.high_capacity or arg & (1 << 30) != 0)) {
                    word |= (1 << 31) | if (c.high_capacity) @as(u32, 1 << 30) else 0;
                    c.state = .ready;
                }
                kind = 0x05;
            },
            6 => {
                if (was != .transfer) return error.Silent;
                if (arg != 2 and arg != 0) self.bad("bus width argument", arg);
                c.wide = arg == 2;
            },
            51 => if (was != .transfer) return error.Silent else {
                c.state = .sending;
            },
            else => self.bad("application command", i),
        } else switch (i) {
            0 => {
                c.state = .idle;
                c.wide = false;
                c.high_speed = false;
                c.rca = 0;
                return 0x04;
            },
            2 => {
                if (was != .ready) return error.Silent;
                c.state = .ident;
                const cid = [15]u8{ 0x03, 'S', 'D', 'S', 'C', '1', '6', 'G', 0x80, 1, 2, 3, 4, 1, 0x4a };
                out[0] = 0x3f;
                @memcpy(out[1..16], &cid);
                return 0x02;
            },
            3 => {
                if (was != .ident and was != .standby) return error.Silent;
                c.state = .standby;
                c.rca = 0xaaaa;
                word = 0xaaaa0000 | 0x500;
            },
            6 => {
                if (was != .transfer or !c.switches) return error.Silent;
                c.state = .sending;
            },
            7 => {
                if (!addressed) return error.Silent;
                if (was != .standby) return error.Silent;
                c.state = .transfer;
                kind = 0x09;
            },
            8 => {
                if (!c.version2 or was != .idle) return error.Silent;
                word = arg & 0xfff;
                kind = 0x01;
            },
            9 => {
                if (!addressed or was != .standby) return error.Silent;
                out[0] = 0x3f;
                for (0..15) |k| out[1 + k] = @truncate(c.csd[k / 4] >> @intCast(24 - 8 * (k % 4)));
                return 0x02;
            },
            12 => {
                kind = 0x09;
                if (was != .sending and was != .receiving) return error.Silent;
                c.state = if (was == .receiving) .programming else .transfer;
                c.write_many = false;
            },
            13 => {
                if (!addressed) return error.Silent;
                c.errors = 0; // (cleared by being read)
            },
            16 => {
                if (was != .transfer) return error.Silent;
                c.block_len = arg;
            },
            17, 18 => {
                if (was != .transfer) return error.Silent;
                c.state = .sending;
            },
            24, 25 => {
                if (was != .transfer) return error.Silent;
                c.state = .receiving;
                c.write_many = i == 25;
                c.write_at = self.sectorOf(arg);
            },
            55 => {
                if (c.mmc) return error.Silent;
                if (c.rca != 0 and !addressed) return error.Silent;
                c.app = true;
                word |= 1 << 5;
            },
            else => {
                self.bad("a command this card has not", i);
                return error.Silent;
            },
        }
        out[0] = if (kind == 0x05) 0x3f else i;
        std.mem.writeInt(u32, out[1..5], word, .big);
        return kind;
    }

    fn status(c: *Card) u32 {
        const busy = c.state == .programming or c.state == .receiving;
        return c.errors | (@as(u32, @backingInt(c.state)) << 9) | (if (busy) 0 else @as(u32, 1 << 8)) | if (c.locked) @as(u32, 1 << 25) else 0;
    }
};
