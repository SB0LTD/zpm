//! SD memory cards (SDSC, SDHC, SDXC) behind any host controller: finds out
//! what card is in the slot, brings it to 4 bits at high speed (3.3 V), and
//! reads and writes 512-byte blocks.
//!
//! Bringing a card up is a sequence of small steps (`step`, called over and
//! over), so a polled core never waits for a card. Reads and writes wait, but
//! every wait has an end: a transfer that fails is stopped, tried again, and
//! tried at slower clocks before it is reported.
//!
//! Nothing here writes to the card's memory except `write`.
//!
//! Commands and registers: SD Physical Layer Simplified Specification.
const std = @import("std");

pub const Error = error{
    /// The card left the slot.
    NoCard,
    /// The controller stopped answering.
    Gone,
    /// No answer from the card, or not in time.
    Timeout,
    /// Damaged on the way (CRC).
    Crc,
    /// The controller gave up on the transfer.
    Failed,
    /// The card said no (its status has an error bit).
    Refused,
    /// Its write protection is on.
    ReadOnly,
    /// Outside the card, or not whole blocks.
    BadRequest,
};

pub const Response = enum {
    none,
    /// Status word.
    r1,
    /// Status word, then the card holds the line while it works.
    r1b,
    /// 128 bits: CID or CSD.
    r2,
    /// OCR (no CRC).
    r3,
    /// New address.
    r6,
    /// Interface condition.
    r7,
};

/// What a host controller has to offer:
///   present(), writeProtected() bool
///   powerUp() Error!bool     one step; true once the card has power and clocks
///   powerDown() void
///   setClock(hz, high_speed) Error!void
///   setWide() Error!void     four data lines
///   command(index, argument, Response) Error![4]u32
///   readSmall(index, argument, out) / writeSmall(index, argument, data)
///                            up to 512 bytes, one block
///   readMany(argument, out) / writeMany(argument, data)
///                            CMD18 / CMD25 with CMD12 at the end
///   stop() void              after a failed transfer
///   nowUs() u64, delay(us) void
///   MAX_BYTES                the most one readMany or writeMany moves
pub fn Card(comptime Host: type) type {
    return struct {
        const Self = @This();

        host: *Host,
        stage: Stage = .empty,
        /// Why a card in the slot is not usable (stage .unusable).
        why: []const u8 = "",
        /// The error and command behind it, for the log.
        failed_with: ?Error = null,
        failed_at: Stage = .empty,
        last_status: u32 = 0,

        // The card, once .ready.
        sectors: u64 = 0,
        cid: [4]u32 = @splat(0),
        csd: [4]u32 = @splat(0),
        ocr: u32 = 0,
        /// Addressed by block, not by byte (SDHC and SDXC).
        by_block: bool = false,
        high_speed: bool = false,
        wide: bool = false,
        read_only: bool = false,
        clock_hz: u32 = 0,
        /// Transfers that had to be tried again.
        retries: u32 = 0,

        rca: u32 = 0,
        version2: bool = false,
        due: u64 = 0,
        deadline: u64 = 0,
        starts: u8 = 0,
        /// High speed was tried and the card did not read right with it.
        avoid_high_speed: bool = false,
        scr: [8]u8 = @splat(0),

        pub const Stage = enum {
            empty,
            debounce,
            power,
            reset,
            interface,
            voltage,
            identify,
            address,
            describe,
            select,
            features,
            width,
            speed,
            check,
            ready,
            unusable,
        };

        const DEBOUNCE_US = 200_000;
        const VOLTAGE_US = 2_000_000;
        /// The first try, one more from a power cycle, one more without high speed.
        const MAX_STARTS = 3;

        pub fn ready(self: *const Self) bool {
            return self.stage == .ready;
        }

        /// One small step: notices a card coming or going, and brings a new
        /// one up. True when `stage` changed to .ready, .unusable or .empty.
        pub fn step(self: *Self) bool {
            const now = self.host.nowUs();
            if (!self.host.present()) {
                if (self.stage == .empty) return false;
                self.host.powerDown();
                const known = self.stage != .debounce;
                self.forget();
                return known;
            }
            if (now < self.due) return false;
            switch (self.stage) {
                .ready, .unusable => return false,
                .empty => {
                    // (its contacts touch one by one while it slides in)
                    self.forget();
                    self.stage = .debounce;
                    self.due = now + DEBOUNCE_US;
                    return false;
                },
                .debounce => {
                    self.stage = .power;
                    return false;
                },
                else => {},
            }
            const at = self.stage;
            self.bringUp() catch |err| {
                if (err == error.NoCard) return false; // (seen on the next step)
                self.failed_with = err;
                self.failed_at = at;
                self.starts += 1;
                self.host.powerDown();
                if (at == .check or at == .speed) self.avoid_high_speed = true;
                if (self.starts >= MAX_STARTS) {
                    self.stage = .unusable;
                    self.why = switch (at) {
                        .voltage => "it does not answer as an SD card (MMC and SDIO are not supported)",
                        .check => "its first block cannot be read",
                        else => "it does not answer",
                    };
                    return true;
                }
                self.stage = .power;
                self.due = now + 50_000; // (its supply runs empty)
                return false;
            };
            return self.stage == .ready or self.stage == .unusable;
        }

        fn forget(self: *Self) void {
            self.* = .{ .host = self.host };
        }

        fn unusable(self: *Self, why: []const u8) void {
            self.host.powerDown();
            self.stage = .unusable;
            self.why = why;
        }

        fn bringUp(self: *Self) Error!void {
            const host = self.host;
            switch (self.stage) {
                .power => {
                    if (!try host.powerUp()) return;
                    self.wide = false;
                    self.high_speed = false;
                    self.clock_hz = IDENTIFY_HZ;
                    self.stage = .reset;
                },
                .reset => {
                    _ = try host.command(0, 0, .none);
                    self.stage = .interface;
                },
                .interface => {
                    // (cards from before version 2 do not know this command)
                    self.version2 = false;
                    if (host.command(8, 0x1aa, .r7)) |r| {
                        if (r[0] & 0xfff != 0x1aa) return error.Refused;
                        self.version2 = true;
                    } else |err| {
                        if (err == error.NoCard or err == error.Gone) return err;
                        _ = try host.command(0, 0, .none);
                    }
                    self.stage = .voltage;
                    self.deadline = host.nowUs() + VOLTAGE_US;
                },
                .voltage => {
                    _ = try host.command(55, 0, .r1);
                    const want: u32 = VOLTAGES | if (self.version2) @as(u32, 1 << 30) else 0;
                    const r = try host.command(41, want, .r3);
                    self.ocr = r[0];
                    if (r[0] & (1 << 31) == 0) {
                        // (it may take a second to start)
                        if (host.nowUs() > self.deadline) return error.Timeout;
                        self.due = host.nowUs() + 10_000;
                        return;
                    }
                    if (r[0] & VOLTAGES == 0) return self.unusable("it needs a voltage this slot does not have");
                    self.by_block = r[0] & (1 << 30) != 0;
                    self.stage = .identify;
                },
                .identify => {
                    self.cid = try host.command(2, 0, .r2);
                    self.stage = .address;
                },
                .address => {
                    const r = try host.command(3, 0, .r6);
                    self.rca = r[0] & 0xffff0000;
                    if (self.rca != 0) self.stage = .describe; // (0 is no address: asked again)
                },
                .describe => {
                    self.csd = try host.command(9, self.rca, .r2);
                    self.sectors = capacity(self.csd) orelse return self.unusable("its size is not one Galaxy knows");
                    self.read_only = bits(self.csd, 12, 2) != 0 or host.writeProtected();
                    self.stage = .select;
                },
                .select => {
                    const r = try host.command(7, self.rca, .r1b);
                    self.last_status = r[0];
                    if (r[0] & STATUS_LOCKED != 0) return self.unusable("it is locked with a password");
                    try self.clock(DEFAULT_HZ, false);
                    if (!self.by_block) _ = try self.checked(16, 512, .r1);
                    self.stage = .features;
                },
                .features => {
                    _ = try host.command(55, self.rca, .r1);
                    try host.readSmall(51, 0, &self.scr);
                    self.stage = .width;
                },
                .width => {
                    if (self.scr[1] & 0x4 != 0) {
                        _ = try host.command(55, self.rca, .r1);
                        _ = try self.checked(6, 2, .r1);
                        try host.setWide();
                        self.wide = true;
                    }
                    self.stage = .speed;
                },
                .speed => {
                    // (from version 1.10 on, and only when it has the command)
                    if (self.scr[0] & 0xf >= 1 and bits(self.csd, 94, 1) != 0 and !self.avoid_high_speed) {
                        var s: [64]u8 = undefined;
                        try host.readSmall(6, 0x00fffff1, &s);
                        // (group 1 supports function 1, and would select it)
                        if (s[13] & 2 != 0 and s[16] & 0xf == 1) {
                            try host.readSmall(6, 0x80fffff1, &s);
                            if (s[16] & 0xf == 1) {
                                host.delay(10); // (8 clocks)
                                self.high_speed = true;
                                try self.clock(HIGH_HZ, true);
                            }
                        }
                    }
                    self.stage = .check;
                },
                .check => {
                    var block: [512]u8 = undefined;
                    try host.readSmall(17, 0, &block);
                    self.stage = .ready;
                },
                .empty, .debounce, .ready, .unusable => {},
            }
        }

        fn clock(self: *Self, hz: u32, high_speed: bool) Error!void {
            try self.host.setClock(hz, high_speed);
            self.clock_hz = hz;
        }

        /// A command whose status must carry no error.
        fn checked(self: *Self, index: u6, argument: u32, response: Response) Error!u32 {
            const r = try self.host.command(index, argument, response);
            self.last_status = r[0];
            if (r[0] & STATUS_PROTECTED != 0) return error.ReadOnly;
            if (r[0] & STATUS_ERRORS != 0) return error.Refused;
            return r[0];
        }

        // ── Blocks ──────────────────────────────────────────────────────

        pub fn read(self: *Self, sector: u64, out: []u8) Error!void {
            try self.inside(sector, out.len);
            var done: usize = 0;
            while (done < out.len) {
                const k = @min(out.len - done, Host.MAX_BYTES);
                try self.moved(sector + done / 512, out[done..][0..k], false);
                done += k;
            }
        }

        pub fn write(self: *Self, sector: u64, data: []const u8) Error!void {
            if (self.stage == .ready and self.read_only) return error.ReadOnly;
            try self.inside(sector, data.len);
            var done: usize = 0;
            while (done < data.len) {
                const k = @min(data.len - done, Host.MAX_BYTES);
                try self.moved(sector + done / 512, @constCast(data[done..][0..k]), true);
                done += k;
            }
        }

        fn inside(self: *const Self, sector: u64, len: usize) Error!void {
            if (self.stage != .ready) return error.NoCard;
            if (len % 512 != 0 or sector > self.sectors or len / 512 > self.sectors - sector) return error.BadRequest;
        }

        const TRIES = 5;

        /// One transfer, tried again after a failure: first as it was, then
        /// at ever slower clocks.
        fn moved(self: *Self, sector: u64, buf: []u8, writing: bool) Error!void {
            var attempt: u32 = 0;
            while (true) {
                const err = if (self.once(sector, buf, writing)) |_| return else |e| e;
                attempt += 1;
                switch (err) {
                    error.NoCard, error.Gone, error.ReadOnly, error.BadRequest => return err,
                    else => {},
                }
                self.failed_with = err;
                self.retries +%= 1;
                self.host.stop();
                if (!self.host.present()) return error.NoCard;
                if (attempt == TRIES) return err;
                if (err == error.Timeout and attempt == 2) return self.lost();
                // It may still be sending, or waiting for data. (Answered
                // with an error when it is neither: not looked at.)
                _ = self.host.command(12, 0, .r1b) catch {};
                self.settled() catch |e| switch (e) {
                    error.NoCard, error.Gone => return e,
                    error.Timeout => return self.lost(),
                    else => {},
                };
                if (attempt >= 2) try self.slower();
            }
        }

        /// It answers nothing any more: no caller waits for it again.
        fn lost(self: *Self) Error {
            self.unusable("it stopped answering");
            return error.Timeout;
        }

        fn once(self: *Self, sector: u64, buf: []u8, writing: bool) Error!void {
            const at: u32 = @intCast(if (self.by_block) sector else sector * 512);
            if (writing) {
                if (buf.len == 512) try self.host.writeSmall(24, at, buf) else try self.host.writeMany(at, buf);
                // The data is safe once the card is out of its programming
                // state and reports no error.
                try self.settled();
            } else if (buf.len == 512) try self.host.readSmall(17, at, buf) else try self.host.readMany(at, buf);
        }

        /// Waits (up to 0.6 s) until the card takes data again.
        fn settled(self: *Self) Error!void {
            const until = self.host.nowUs() + 600_000;
            while (true) {
                const s = try self.checked(13, self.rca, .r1);
                // (ready for data, in the transfer state)
                if (s & (1 << 8) != 0 and (s >> 9) & 0xf == 4) return;
                if (self.host.nowUs() > until) return error.Timeout;
                self.host.delay(100);
            }
        }

        fn slower(self: *Self) Error!void {
            for ([_]u32{ 25_000_000, 10_000_000 }) |hz| if (hz < self.clock_hz) return self.clock(hz, self.high_speed);
        }

        /// The card's product name (5 characters, printable ones only).
        pub fn name(self: *const Self, out: *[5]u8) []const u8 {
            for (out, 0..) |*c, i| {
                c.* = @truncate(bits(self.cid, 96 - 8 * @as(u7, @intCast(i)), 8));
                if (c.* < 0x20 or c.* > 0x7e) c.* = '?';
            }
            return std.mem.trim(u8, out, " ");
        }

        pub fn kind(self: *const Self) []const u8 {
            // (over 32 GB is SDXC by definition)
            return if (!self.by_block) "SDSC" else if (self.sectors > 64 * 1024 * 1024) "SDXC" else "SDHC";
        }
    };
}

pub const IDENTIFY_HZ = 250_000;
pub const DEFAULT_HZ = 25_000_000;
pub const HIGH_HZ = 50_000_000;
/// 3.0 to 3.4 V.
const VOLTAGES: u32 = 0x003c0000;

pub const STATUS_LOCKED: u32 = 1 << 25;
const STATUS_PROTECTED: u32 = 1 << 26;
/// Out of range, address, block length, erase, lock, illegal command (of the
/// command itself), ECC, controller, general error.
const STATUS_ERRORS: u32 = (1 << 31) | (1 << 30) | (1 << 29) | (1 << 28) | (1 << 27) | (1 << 24) | (1 << 21) | (1 << 20) | (1 << 19);

/// `len` bits from bit `lo` of a 128-bit register (word 0 holds bits 127:96).
pub fn bits(r: [4]u32, lo: u7, len: u6) u32 {
    const v = (@as(u128, r[0]) << 96) | (@as(u128, r[1]) << 64) | (@as(u128, r[2]) << 32) | r[3];
    return @truncate((v >> lo) & ((@as(u128, 1) << len) - 1));
}

/// The card's size in 512-byte sectors, from its CSD.
pub fn capacity(csd: [4]u32) ?u64 {
    switch (bits(csd, 126, 2)) {
        0 => {
            const block: u6 = @intCast(bits(csd, 80, 4));
            if (block < 9 or block > 11) return null;
            const shift: u6 = @intCast(bits(csd, 47, 3) + 2);
            return ((@as(u64, bits(csd, 62, 12)) + 1) << shift) << (block - 9);
        },
        1 => return (@as(u64, bits(csd, 48, 22)) + 1) * 1024,
        else => return null,
    }
}

test "capacity from both CSD layouts" {
    // (a 2 GB SDSC card with 1024-byte blocks, an 8 GB SDHC and a 64 GB SDXC card)
    try std.testing.expectEqual(@as(?u64, 3919872), capacity(.{ 0x002d0032, 0x135a83bc, 0xf6dbcf80, 0x16400000 }));
    try std.testing.expectEqual(@as(?u64, 15523840), capacity(.{ 0x400e0032, 0x5b590000, 0x3b377f80, 0x0a400000 }));
    try std.testing.expectEqual(@as(?u64, 124735488), capacity(.{ 0x400e0032, 0x5b590001, 0xdbd37f80, 0x0a400000 }));
    try std.testing.expectEqual(@as(?u64, null), capacity(.{ 0x800e0032, 0, 0, 0 }));
}
