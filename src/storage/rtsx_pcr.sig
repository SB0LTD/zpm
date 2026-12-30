//! Realtek RTS522A PCI Express card reader (10ec:522a), the microSD slot of
//! many laptops, as a host controller for sd_card.sig. 3.3 V signalling, up
//! to 50 MHz on 4 lines (25 MB/s). The 1.8 V modes (SDR50, SDR104) need a
//! voltage switch and a tuned sample point and are not used.
//!
//! The chip's own registers are bytes behind one 32-bit window (HAIMR). An SD
//! command is a list of register writes, checks and reads that the chip
//! fetches from memory and runs by itself; what it read comes back over the
//! start of the same list. Bulk data moves by DMA beside such a list.
//!
//! Everything is polled; every wait has a limit.
//!
//! Registers, values and their order follow FreeBSD's rtsx(4)
//! (sys/dev/rtsx, BSD-2-Clause; derived from OpenBSD's rtsx(4)):
//! Copyright (c) 2006 Uwe Stuehler, 2012 Stefan Sperling, 2020 Henri
//! Hennebert, Gary Jennejohn and Jesper Schmitz Mouridsen.
const std = @import("std");
pub const sd = @import("sd_card.sig");

pub const VENDOR: u16 = 0x10ec;
pub const DEVICE: u16 = 0x522a;

pub const Error = sd.Error;

/// 32-bit registers of the memory BAR.
pub const reg = struct {
    pub const HCBAR = 0x00;
    pub const HCBCTLR = 0x04;
    pub const HDBAR = 0x08;
    pub const HDBCTLR = 0x0c;
    pub const HAIMR = 0x10;
    pub const BIPR = 0x14;
    pub const BIER = 0x18;
};
const START_CMD: u32 = 1 << 31;
const AUTO_RESPONSE: u32 = 1 << 30;
const STOP: u32 = 1 << 28;
const TRIGGER_DMA: u32 = 1 << 31;
const DMA_READ: u32 = 1 << 29;
const TRANSFER_OK: u32 = 1 << 29;
const TRANSFER_FAIL: u32 = 1 << 28;
const SD_CHANGED: u32 = 1 << 25;
const WRITE_PROTECT: u32 = 1 << 19;
const SD_PRESENT: u32 = 1 << 16;

/// The chip's internal byte registers.
pub const chip = struct {
    pub const PPBUF = 0xfa00;
    pub const FPDCTL = 0xfc00;
    pub const CLK_CTL = 0xfc02;
    pub const CLK_DIV = 0xfc03;
    pub const SSC_DIV_N = 0xfc0f;
    pub const SSC_CTL1 = 0xfc11;
    pub const SSC_CTL2 = 0xfc12;
    pub const RCCTL = 0xfc14;
    pub const OLT_LED_CTL = 0xfc1e;
    pub const GPIO_CTL = 0xfc1f;
    pub const CARD_CLK_SOURCE = 0xfc2e;
    pub const CARD_PWR_CTL = 0xfd50;
    pub const CARD_SHARE_MODE = 0xfd52;
    pub const CARD_DRIVE_SEL = 0xfd53;
    pub const CARD_STOP = 0xfd54;
    pub const CARD_OE = 0xfd55;
    pub const SD30_CLK_DRIVE = 0xfd5a;
    pub const CARD_DATA_SOURCE = 0xfd5b;
    pub const CARD_SELECT = 0xfd5c;
    pub const SD30_CMD_DRIVE = 0xfd5e;
    pub const SD30_DAT_DRIVE = 0xfd5f;
    pub const PULL_CTL2 = 0xfd61;
    pub const PULL_CTL3 = 0xfd62;
    pub const CARD_CLK_EN = 0xfd69;
    pub const SD_CFG1 = 0xfda0;
    pub const SD_CFG2 = 0xfda1;
    pub const SD_STAT1 = 0xfda3;
    pub const SD_BUS_STAT = 0xfda5;
    pub const SD_SAMPLE_POINT = 0xfda7;
    pub const SD_PUSH_POINT = 0xfda8;
    pub const SD_CMD0 = 0xfda9;
    pub const SD_BYTE_CNT_L = 0xfdaf;
    pub const SD_BYTE_CNT_H = 0xfdb0;
    pub const SD_BLOCK_CNT_L = 0xfdb1;
    pub const SD_BLOCK_CNT_H = 0xfdb2;
    pub const SD_TRANSFER = 0xfdb3;
    pub const IRQSTAT0 = 0xfe21;
    pub const DMATC0 = 0xfe28;
    pub const DMACTL = 0xfe2c;
    pub const RBCTL = 0xfe34;
    pub const PHY_RWCTL = 0xfe3c;
    pub const PHY_DATA0 = 0xfe3d;
    pub const PHY_DATA1 = 0xfe3e;
    pub const PHY_ADDR = 0xfe3f;
    pub const LTR_CTL = 0xfe4a;
    pub const OBFF_CFG = 0xfe4c;
    pub const PCLK_CTL = 0xfe55;
    pub const ASPM_FORCE_CTL = 0xfe57;
    pub const PM_CLK_FORCE_CTL = 0xfe58;
    pub const FUNC_FORCE_CTL = 0xfe59;
    pub const CHANGE_LINK_STATE = 0xfe5b;
    pub const PERST_GLITCH = 0xfe5c;
    pub const HOST_SLEEP_STATE = 0xfe60;
    pub const PM_EVENT_DEBUG = 0xfe71;
    pub const NFTS_TX_CTRL = 0xfe72;
    pub const PWR_GATE_CTRL = 0xfe75;
    pub const LDO_PWR_SEL = 0xfe78;
    pub const VERSION = 0xfe90;
    pub const PETXCFG = 0xff03;
    pub const PM_CTRL3 = 0xff7e;
};

/// Config space words where the laptop's maker left board settings.
pub const SETTING1 = 0x724;
pub const SETTING2 = 0x814;

const op = struct {
    const read: u32 = 0;
    const write: u32 = 1;
    const check: u32 = 2;
};

/// Transfer modes (SD_TRANSFER, with the start bit).
const NORMAL_READ = 0x8c;
const AUTO_WRITE3 = 0x81;
const AUTO_READ1 = 0x8d;
const COMMAND_RESPONSE = 0x88;
const TRANSFER_END = 0x40;
const TRANSFER_IDLE = 0x20;

/// Response settings (SD_CFG2): length, CRC-7 check, busy wait.
fn responseBits(r: sd.Response) u8 {
    return switch (r) {
        .none => 0x04,
        .r1, .r6, .r7 => 0x01,
        .r1b => 0x09,
        .r2 => 0x02,
        .r3 => 0x05,
    };
}

pub const Clock = struct { divide: u8, n: u8, div: u8, depth: u8, mcu: u8 };

/// The clock generator's settings for a card clock of `hz`. The generator
/// runs at twice the card's clock; the identification clock is the 30 MHz
/// setting divided by 128 (234 kHz).
pub fn clockFor(hz: u32) Clock {
    const slow = hz <= 1_000_000;
    const mhz: u32 = if (slow) 30 else hz / 1_000_000 * 2;
    var n = mhz - 2;
    var div: u8 = 1;
    while (n < 80 and div < 4) : (div += 1) n = (n + 2) * 2 - 2;
    // Spread spectrum depth: 500 kHz, less one step for the doubled clock
    // and one for every halving.
    const depth: u8 = if (3 > div - 1) 3 - (div - 1) else 1;
    return .{ .divide = if (slow) 0x80 else 0, .n = @intCast(n), .div = div, .depth = depth, .mcu = @intCast(@min(125 / mhz + 3, 15)) };
}

/// Memory the chip reads and writes: below 4 GiB, contiguous, page aligned,
/// as the processor sees them. `bus`: what to add for the chip's view (0 where
/// both use physical addresses).
pub const Memory = struct {
    commands: u64,
    data: u64,
    bus: u64 = 0,
    pub const command_pages = 1;
    pub const data_pages = 16;
};

/// `Io`: read32(offset), write32(offset, value) on the BAR; config32(offset);
/// nowUs(); delay(us); relax(); barrier().
pub fn Reader(comptime Io: type) type {
    return struct {
        const Self = @This();
        pub const MAX_BYTES = Memory.data_pages * 4096;

        io: *Io,
        mem: Memory,
        version: u8 = 0,
        used: u32 = 0,
        power: enum { off, partial, clocking, on } = .off,
        due: u64 = 0,
        /// For the log after a failure: the pending bits, SD_STAT1, and the
        /// last SD command.
        last_pending: u32 = 0,
        last_stat: u8 = 0,
        last_command: u8 = 0,

        // ── Byte registers ──────────────────────────────────────────────

        fn window(self: *Self, request: u32) Error!u8 {
            self.io.write32(reg.HAIMR, request);
            const until = self.io.nowUs() + 10_000;
            while (true) {
                const v = self.io.read32(reg.HAIMR);
                if (v == 0xffffffff) return error.Gone;
                if (v & (1 << 31) == 0) return @truncate(v);
                if (self.io.nowUs() > until) return error.Gone;
                self.io.relax();
            }
        }

        pub fn get(self: *Self, at: u16) Error!u8 {
            return self.window((1 << 31) | (@as(u32, at & 0x3fff) << 16));
        }

        /// The bits of `mask` in register `at` become those of `value`.
        fn set(self: *Self, at: u16, mask: u8, value: u8) Error!void {
            const back = try self.window((3 << 30) | (@as(u32, at & 0x3fff) << 16) | (@as(u32, mask) << 8) | value);
            if (back != value) return error.Gone; // (the write is echoed)
        }

        fn setPhy(self: *Self, at: u8, value: u16) Error!void {
            try self.set(chip.PHY_DATA0, 0xff, @truncate(value));
            try self.set(chip.PHY_DATA1, 0xff, @truncate(value >> 8));
            try self.set(chip.PHY_ADDR, 0xff, at);
            try self.set(chip.PHY_RWCTL, 0xff, 0x81);
            const until = self.io.nowUs() + 10_000;
            while (try self.get(chip.PHY_RWCTL) & 0x80 != 0) {
                if (self.io.nowUs() > until) return error.Timeout;
                self.io.relax();
            }
        }

        /// The chip made ready, its slot off. `latency`: PCI Express latency
        /// reporting is on (Device Control 2).
        pub fn start(self: *Self, latency: bool) Error!void {
            if (self.io.read32(reg.BIPR) == 0xffffffff) return error.Gone;
            // (pending bits only show for enabled interrupts; the function's
            // interrupt line stays off, see the caller)
            self.io.write32(reg.BIER, TRANSFER_OK | TRANSFER_FAIL | SD_CHANGED);
            self.version = try self.get(chip.VERSION) & 0xf;

            // The board's drive strengths, unless its maker left none.
            var drive: u8 = 0x41;
            var strength: u2 = 3;
            var reversed = false;
            const s1 = self.io.config32(SETTING1);
            if (s1 & (1 << 24) == 0) {
                drive = 0x01 | (@as(u8, @truncate((s1 >> 25) & 1)) << 6);
                const s2 = self.io.config32(SETTING2);
                strength = @truncate(s2 >> 5);
                reversed = s2 & 0x4000 != 0;
            }

            try self.set(chip.FPDCTL, 0x01, 0); // the clock generator's power
            self.io.delay(200);

            try self.set(chip.PM_CTRL3, 0x10, 0);
            if (self.version == 0) try self.setPhy(0x03, 0xc152);
            try self.setPhy(0x02, 0x0a1f);
            try self.setPhy(0x1a, 0x2546);
            try self.setPhy(0x1d, 0x0004);
            try self.setPhy(0x1e, 0x5c7f);

            const led: u8 = 0x02;
            const list = [_][3]u16{
                .{ chip.CLK_DIV, 0x07, 0x07 },
                .{ chip.HOST_SLEEP_STATE, 0x03, 0 },
                .{ chip.CARD_CLK_EN, 0x1e, 0 },
                .{ chip.CHANGE_LINK_STATE, 0x0a, 0 },
                .{ chip.CARD_DRIVE_SEL, 0xff, drive },
                .{ chip.SSC_CTL1, 0xff, 0x50 },
                .{ chip.SSC_CTL2, 0xff, 0x12 },
                .{ chip.CHANGE_LINK_STATE, 0x16, 0x10 },
                .{ chip.IRQSTAT0, 0x20, 0x20 },
                .{ chip.PERST_GLITCH, 0xff, 0x80 },
                .{ chip.RCCTL, 0x01, 0 },
                .{ chip.NFTS_TX_CTRL, 0x02, 0 }, // pending bits clear by writing them
                .{ chip.FPDCTL, 0x02, 0x02 },
                .{ chip.GPIO_CTL, led, led },
                .{ chip.ASPM_FORCE_CTL, 0x3f, 0 },
                .{ chip.LDO_PWR_SEL, 0x03, 0 },
                .{ chip.LDO_PWR_SEL, 0x03, 0x01 },
                .{ chip.OLT_LED_CTL, 0x0f, 0x02 },
                .{ chip.LTR_CTL, if (latency) 0xff else 0, if (latency) 0xa3 else 0 },
                .{ chip.OBFF_CFG, 0x03, 0x03 },
            };
            for (list) |e| if (e[1] != 0) try self.set(e[0], @intCast(e[1]), @intCast(e[2]));
            try self.drive33(strength);
            const last = [_][3]u16{
                .{ chip.PETXCFG, 0xb8, if (reversed) 0xb8 else 0x88 },
                .{ chip.PM_CTRL3, 0x10, 0 },
                .{ chip.FUNC_FORCE_CTL, 0x02, 0x02 },
                .{ chip.PCLK_CTL, 0x04, 0x04 },
                .{ chip.PM_EVENT_DEBUG, 0x08, 0x08 },
                .{ chip.PM_CLK_FORCE_CTL, 0xff, 0x11 },
            };
            for (last) |e| try self.set(e[0], @intCast(e[1]), @intCast(e[2]));
            try self.slotOff(); // (Windows may have left it on)
            self.io.write32(reg.BIPR, self.io.read32(reg.BIPR));
        }

        fn drive33(self: *Self, strength: u2) Error!void {
            const table = [4]u8{ 0x13, 0x96, 0x7f, 0x96 };
            const v = table[strength];
            for ([_]u16{ chip.SD30_CLK_DRIVE, chip.SD30_CMD_DRIVE, chip.SD30_DAT_DRIVE }) |r| try self.set(r, 0xff, v);
        }

        // ── The slot ────────────────────────────────────────────────────

        pub fn present(self: *Self) bool {
            const v = self.io.read32(reg.BIPR);
            return v != 0xffffffff and v & SD_PRESENT != 0;
        }

        pub fn writeProtected(self: *Self) bool {
            return self.io.read32(reg.BIPR) & WRITE_PROTECT != 0;
        }

        fn slotOff(self: *Self) Error!void {
            self.power = .off;
            try self.set(chip.CARD_CLK_EN, 0x04, 0);
            try self.set(chip.CARD_OE, 0x04, 0);
            try self.set(chip.CARD_PWR_CTL, 0x13, 0x03);
            try self.set(chip.PWR_GATE_CTRL, 0x06, 0);
            try self.set(chip.PULL_CTL2, 0xff, 0x55);
            try self.set(chip.PULL_CTL3, 0xff, 0xd5);
        }

        pub fn powerDown(self: *Self) void {
            self.abort();
            self.slotOff() catch {};
        }

        /// Power in two stages (a current peak otherwise), then a running
        /// clock for a while: a card wants 74 cycles before its first command.
        pub fn powerUp(self: *Self) Error!bool {
            const now = self.io.nowUs();
            if (self.power != .off and now < self.due) return self.power == .on;
            switch (self.power) {
                .off => {
                    try self.set(chip.CARD_SELECT, 0x07, 0x02);
                    try self.set(chip.CARD_SHARE_MODE, 0x0f, 0x04);
                    try self.set(chip.CARD_CLK_EN, 0x04, 0x04);
                    try self.set(chip.PULL_CTL2, 0xff, 0xaa);
                    try self.set(chip.PULL_CTL3, 0xff, 0xe9);
                    try self.set(chip.CARD_PWR_CTL, 0x03, 0x01);
                    try self.set(chip.PWR_GATE_CTRL, 0x06, 0x02);
                    self.power = .partial;
                    self.due = now + 20_000;
                },
                .partial => {
                    try self.set(chip.CARD_PWR_CTL, 0x03, 0);
                    try self.set(chip.PWR_GATE_CTRL, 0x06, 0x06);
                    try self.set(chip.CARD_OE, 0xff, 0x04);
                    self.io.delay(200);
                    try self.setPhy(0x08, 0x57e4); // 3.3 V on the lines
                    try self.set(chip.SD_CFG1, 0x03, 0); // one line
                    try self.setClock(sd.IDENTIFY_HZ, false);
                    try self.set(chip.SD_BUS_STAT, 0xc0, 0x80);
                    self.power = .clocking;
                    self.due = now + 5_000;
                },
                .clocking => {
                    try self.set(chip.SD_BUS_STAT, 0xc0, 0);
                    self.power = .on;
                },
                .on => {},
            }
            return self.power == .on;
        }

        pub fn setWide(self: *Self) Error!void {
            try self.set(chip.SD_CFG1, 0x03, 0x01);
        }

        pub fn setClock(self: *Self, hz: u32, high_speed: bool) Error!void {
            // Edges: early drive and late sampling at high speed.
            try self.set(chip.SD_CFG1, 0x0c, 0);
            try self.set(chip.CLK_CTL, 0x01, 0x01);
            try self.set(chip.CARD_CLK_SOURCE, 0xff, 0x24);
            try self.set(chip.CLK_CTL, 0x01, 0);
            if (high_speed) try self.set(chip.SD_PUSH_POINT, 0x10, 0x10) else try self.set(chip.SD_PUSH_POINT, 0xff, 0);
            try self.set(chip.SD_SAMPLE_POINT, 0x08, if (high_speed) 0x08 else 0);

            const c = clockFor(hz);
            try self.set(chip.SD_CFG1, 0xc0, c.divide);
            try self.set(chip.CLK_CTL, 0x01, 0x01);
            try self.set(chip.CLK_DIV, 0xff, (c.div << 4) | c.mcu);
            try self.set(chip.SSC_CTL1, 0x80, 0);
            try self.set(chip.SSC_CTL2, 0x07, c.depth);
            try self.set(chip.SSC_DIV_N, 0xff, c.n);
            try self.set(chip.SSC_CTL1, 0x80, 0x80);
            self.io.delay(200);
            try self.set(chip.CLK_CTL, 0x01, 0);
        }

        // ── Lists of register operations ────────────────────────────────

        fn push(self: *Self, what: u32, at: u16, mask: u8, value: u8) void {
            const list: [*]volatile u32 = @ptrFromInt(self.mem.commands);
            list[self.used] = (what << 30) | (@as(u32, at & 0x3fff) << 16) | (@as(u32, mask) << 8) | value;
            self.used += 1;
        }

        fn begin(self: *Self, index: u6, argument: u32) void {
            self.used = 0;
            self.last_command = index;
            self.push(op.write, chip.SD_CMD0, 0xff, 0x40 | @as(u8, index));
            for (0..4) |i| self.push(op.write, @intCast(chip.SD_CMD0 + 1 + i), 0xff, @truncate(argument >> @intCast(24 - 8 * i)));
        }

        fn pushSize(self: *Self, blocks: u16, bytes: u16) void {
            self.push(op.write, chip.SD_BLOCK_CNT_L, 0xff, @truncate(blocks));
            self.push(op.write, chip.SD_BLOCK_CNT_H, 0xff, @truncate(blocks >> 8));
            self.push(op.write, chip.SD_BYTE_CNT_L, 0xff, @truncate(bytes));
            self.push(op.write, chip.SD_BYTE_CNT_H, 0xff, @truncate(bytes >> 8));
        }

        fn pushTransfer(self: *Self, mode: u8, until: u8) void {
            self.push(op.write, chip.SD_TRANSFER, 0xff, mode);
            self.push(op.check, chip.SD_TRANSFER, until, until);
        }

        fn ack(self: *Self) void {
            self.io.write32(reg.BIPR, TRANSFER_OK | TRANSFER_FAIL);
        }

        /// Runs the list and waits for its end; what it read is then in
        /// `answers`.
        fn run(self: *Self, limit_us: u64) Error!void {
            self.launch();
            try self.wait(limit_us);
        }

        fn launch(self: *Self) void {
            self.ack();
            self.io.barrier();
            self.io.write32(reg.HCBAR, @intCast(self.mem.commands +% self.mem.bus));
            self.io.write32(reg.HCBCTLR, (self.used * 4) | START_CMD | AUTO_RESPONSE);
        }

        fn wait(self: *Self, limit_us: u64) Error!void {
            const until = self.io.nowUs() + limit_us;
            while (true) {
                const v = self.io.read32(reg.BIPR);
                self.last_pending = v;
                if (v == 0xffffffff) return error.Gone;
                if (v & TRANSFER_FAIL != 0) {
                    self.last_stat = self.get(chip.SD_STAT1) catch 0;
                    self.abort();
                    if (v & SD_PRESENT == 0) return error.NoCard;
                    return if (self.last_stat & 0xe0 != 0) error.Crc else error.Failed;
                }
                if (v & TRANSFER_OK != 0) {
                    self.ack();
                    self.io.barrier();
                    return;
                }
                if (v & SD_PRESENT == 0) {
                    self.abort();
                    return error.NoCard;
                }
                if (self.io.nowUs() > until) {
                    self.last_stat = self.get(chip.SD_STAT1) catch 0;
                    self.abort();
                    return error.Timeout;
                }
                self.io.relax();
            }
        }

        fn answers(self: *Self) [*]const volatile u8 {
            return @ptrFromInt(self.mem.commands);
        }

        /// Whatever runs ends here, and its error is cleared.
        fn abort(self: *Self) void {
            self.io.write32(reg.HCBCTLR, STOP);
            self.io.write32(reg.HDBCTLR, STOP);
            self.set(chip.DMACTL, 0x80, 0x80) catch {};
            self.set(chip.RBCTL, 0x80, 0x80) catch {};
            self.set(chip.CARD_STOP, 0x44, 0x44) catch {};
            self.ack();
        }

        pub fn stop(self: *Self) void {
            self.abort();
        }

        // ── SD commands ─────────────────────────────────────────────────

        // (the chip itself notices a card that does not answer; these are for
        // a chip that does not either. A card may be busy for half a second.)
        const COMMAND_US = 100_000;
        const BUSY_US = 600_000;
        const DATA_US = 600_000;

        pub fn command(self: *Self, index: u6, argument: u32, response: sd.Response) Error![4]u32 {
            self.begin(index, argument);
            self.push(op.write, chip.SD_CFG2, 0xff, responseBits(response));
            self.push(op.write, chip.CARD_DATA_SOURCE, 0x01, 0x01);
            self.pushTransfer(COMMAND_RESPONSE, TRANSFER_END | TRANSFER_IDLE);
            switch (response) {
                .none => {},
                .r2 => for (0..16) |i| self.push(op.read, @intCast(chip.PPBUF + i), 0, 0),
                else => for (0..5) |i| self.push(op.read, @intCast(chip.SD_CMD0 + i), 0, 0),
            }
            self.push(op.read, chip.SD_STAT1, 0, 0);
            try self.run(if (response == .r1b) BUSY_US else COMMAND_US);
            // Byte 0 is the check's, byte 1 the response's own first byte.
            const a = self.answers();
            var out: [4]u32 = @splat(0);
            switch (response) {
                .none => {},
                .r2 => {
                    // (15 bytes: the chip keeps the CRC to itself)
                    for (0..15) |i| out[i / 4] |= @as(u32, a[2 + i]) << @intCast(24 - 8 * (i % 4));
                },
                else => {
                    for (0..4) |i| out[0] |= @as(u32, a[2 + i]) << @intCast(24 - 8 * i);
                    // (a status names no command: R3's first byte is all ones)
                    if (response != .r3 and a[1] & 0x3f != index) return error.Failed;
                },
            }
            return out;
        }

        /// One block of up to 512 bytes through the chip's small buffer.
        pub fn readSmall(self: *Self, index: u6, argument: u32, out: []u8) Error!void {
            if (out.len == 0 or out.len > 512) return error.BadRequest;
            self.begin(index, argument);
            self.pushSize(1, @intCast(out.len));
            self.push(op.write, chip.SD_CFG2, 0xff, 0x01);
            self.push(op.write, chip.CARD_DATA_SOURCE, 0x01, 0x01);
            self.pushTransfer(NORMAL_READ, TRANSFER_END);
            try self.run(DATA_US);
            var done: usize = 0;
            while (done < out.len) {
                const k = @min(out.len - done, 256);
                self.used = 0;
                for (0..k) |i| self.push(op.read, @intCast(chip.PPBUF + done + i), 0, 0);
                try self.run(DATA_US);
                const a = self.answers();
                for (out[done..][0..k], 0..) |*b, i| b.* = a[i];
                done += k;
            }
        }

        pub fn writeSmall(self: *Self, index: u6, argument: u32, data: []const u8) Error!void {
            if (data.len == 0 or data.len > 512) return error.BadRequest;
            _ = try self.command(index, argument, .r1);
            var done: usize = 0;
            while (done < data.len) {
                const k = @min(data.len - done, 256);
                self.used = 0;
                for (data[done..][0..k], 0..) |b, i| self.push(op.write, @intCast(chip.PPBUF + done + i), 0xff, b);
                try self.run(DATA_US);
                done += k;
            }
            self.used = 0;
            self.pushSize(1, @intCast(data.len));
            self.push(op.write, chip.SD_CFG2, 0xff, 0x00);
            self.pushTransfer(AUTO_WRITE3, TRANSFER_END);
            try self.run(DATA_US);
        }

        fn pushDma(self: *Self, len: u32, from_card: bool) void {
            self.push(op.write, chip.IRQSTAT0, 0x80, 0x80);
            for (0..4) |i| self.push(op.write, @intCast(chip.DMATC0 + 3 - i), 0xff, @truncate(len >> @intCast(24 - 8 * i)));
            self.push(op.write, chip.DMACTL, 0x33, 0x21 | @as(u8, if (from_card) 0x02 else 0));
            self.push(op.write, chip.CARD_DATA_SOURCE, 0x01, 0x00);
        }

        fn moveData(self: *Self, len: u32, from_card: bool) Error!void {
            self.launch();
            self.io.write32(reg.HDBAR, @intCast(self.mem.data +% self.mem.bus));
            self.io.write32(reg.HDBCTLR, TRIGGER_DMA | (if (from_card) DMA_READ else 0) | len);
            try self.wait(DATA_US);
        }

        /// Whole blocks, 2 or more; the chip ends the transfer (CMD12) itself.
        pub fn readMany(self: *Self, argument: u32, out: []u8) Error!void {
            if (out.len < 1024 or out.len > MAX_BYTES or out.len % 512 != 0) return error.BadRequest;
            self.begin(18, argument);
            self.pushSize(@intCast(out.len / 512), 512);
            self.pushDma(@intCast(out.len), true);
            self.push(op.write, chip.SD_CFG2, 0xff, 0x01);
            self.pushTransfer(AUTO_READ1, TRANSFER_END);
            try self.moveData(@intCast(out.len), true);
            @memcpy(out, @as([*]const u8, @ptrFromInt(self.mem.data))[0..out.len]);
        }

        pub fn writeMany(self: *Self, argument: u32, data: []const u8) Error!void {
            if (data.len < 1024 or data.len > MAX_BYTES or data.len % 512 != 0) return error.BadRequest;
            @memcpy(@as([*]u8, @ptrFromInt(self.mem.data))[0..data.len], data);
            _ = try self.command(25, argument, .r1);
            self.used = 0;
            self.pushSize(@intCast(data.len / 512), 512);
            self.pushDma(@intCast(data.len), false);
            self.push(op.write, chip.SD_CFG2, 0xff, 0x84);
            self.pushTransfer(AUTO_WRITE3, TRANSFER_END);
            try self.moveData(@intCast(data.len), false);
            _ = try self.command(12, 0, .r1b);
        }

        pub fn nowUs(self: *Self) u64 {
            return self.io.nowUs();
        }
        pub fn delay(self: *Self, us: u64) void {
            self.io.delay(us);
        }
    };
}

test {
    _ = @import("rtsx_pcr_test.sig");
    _ = sd;
}
