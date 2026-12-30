//! A pretend AHCI controller with drives on its ports for tests, written
//! from the Serial ATA AHCI specification 1.3.1 and the ATA command set, not
//! from the driver. It keeps the registers' rules (3.1, 3.3, 10.1 to 10.6),
//! reads command headers, tables and FISes out of memory by itself, holds
//! back what a write cache would lose, and keeps the first thing done wrong
//! in `wrong`.
const std = @import("std");

pub const Chip = struct {
    pub const EDGE = 600;

    pub const Kind = enum { empty, disk, optical, multiplier, silent };
    pub const Port = struct {
        kind: Kind = .empty,
        blocks: u64 = 500118192,
        shift: u6 = 9,
        long: bool = true,
        rotating: bool = false,
        cached: bool = true,
        locked: bool = false,
        removable: bool = false,
        external: bool = false,
        hot_plug: bool = false,
        model: []const u8 = "SAMSUNG SSD PM851 mSATA 256GB",
        serial: []const u8 = "S1KRNYAF500123",
        cache: []u8 = &.{},
        medium: []u8 = &.{},
        /// Until its link is up, and until it is ready after that.
        link_after: u64 = 60_000,
        spin_after: u64 = 200_000,

        // Registers.
        clb: u64 = 0,
        fb: u64 = 0,
        is: u32 = 0,
        cmd: u32 = 0,
        cr: bool = false,
        fr: bool = false,
        /// The engines run on for a moment after they are told to stop.
        cr_off: ?u64 = null,
        fr_off: ?u64 = null,
        busy: u8 = 0x7f,
        err: u8 = 0,
        sig: u32 = 0xffff_ffff,
        det: u8 = 0,
        sctl: u32 = 0,
        serr: u32 = 0,
        ci: u32 = 0,
        halted: bool = false,
        waiting_fis: bool = false,
        link_at: ?u64 = null,
        ready_at: ?u64 = null,
        job_at: ?u64 = null,
        reset_since: u64 = 0,
        parked: bool = false,

        // What goes wrong, on request.
        swallow: u32 = 0,
        /// So many of the next commands (of this kind, 0 for any) end with
        /// this error register and status.
        fail: struct { code: u8 = 0, err: u8 = 0, status: u8 = 0x51, times: u32 = 0 } = .{},
        link_errors: u32 = 0,
        short: u32 = 0,
        /// Its command engine only stops with a COMRESET.
        stuck: bool = false,
        /// It does not come back from a COMRESET.
        lost: bool = false,

        // What happened.
        commands: u32 = 0,
        writes: u32 = 0,
        flushes: u32 = 0,
        parks: u32 = 0,
        resets: u32 = 0,
        last_code: u8 = 0,
        last_count: u16 = 0,
        mode: u16 = 0,
    };

    ram: []align(4096) u8,
    /// Where the chip sees `ram`: 1 GiB, or where the processor does.
    view: u64 = 0x4000_0000,
    ports: [32]Port = @splat(.{}),
    implemented: u32 = 1,
    wrong: ?[]const u8 = null,
    detail: u64 = 0,
    now: u64 = 5_000,

    wide: bool = true, // 64-bit addresses
    staggered: bool = false,
    version: u32 = 0x0001_0301,
    /// Bits of CAP.NP beyond the implemented ports.
    np: u5 = 5,
    forgets_ports: bool = false,
    ghc: u32 = 0,
    reset_done: ?u64 = null,
    has_handoff: bool = false,
    bohc: u32 = 0,
    bios_lets_go: ?u64 = null,
    bios_after: u64 = 10_000,
    bios_busy: bool = false,
    bios_never: bool = false,
    remap: u32 = 0,
    /// The drive is another one once a command was swallowed.
    swap_on_swallow: ?[]const u8 = null,

    dead: bool = false,
    reset_hangs: bool = false,
    hba_resets: u32 = 0,
    dma_stopped: bool = false,

    pub fn memory(self: *Chip, data_pages: u32) @import("ahci.sig").Memory {
        return .{ .base = @intFromPtr(self.ram.ptr), .data_pages = data_pages, .bus = self.bus() };
    }
    fn bus(self: *Chip) u64 {
        return self.view -% @intFromPtr(self.ram.ptr);
    }

    fn fault(self: *Chip, why: []const u8, detail: u64) void {
        if (self.wrong != null) return;
        self.wrong = why;
        self.detail = detail;
    }

    fn dma(self: *Chip, at: u64, len: usize) ?[]u8 {
        const base = self.view;
        if (self.dma_stopped or at < base or at - base > self.ram.len or len > self.ram.len - (at - base)) {
            self.fault("memory that is not its own", at);
            return null;
        }
        return self.ram[@intCast(at - base)..][0..len];
    }

    /// Pulled out of its bay and put back, or another drive in its place,
    /// while the controller stays on: what the cache held is gone.
    pub fn replug(self: *Chip, p: *Port) void {
        _ = self;
        @memcpy(p.cache, p.medium);
        p.serr |= (1 << 26) | (1 << 16);
        p.busy = 0x80;
        p.waiting_fis = true;
        p.parked = false;
    }

    /// The machine loses its power without a word.
    pub fn powerCut(self: *Chip) void {
        self.ghc = 0;
        for (&self.ports) |*p| {
            @memcpy(p.cache, p.medium);
            self.resetPort(p);
            p.clb = 0;
            p.fb = 0;
        }
    }

    fn resetPort(self: *Chip, p: *Port) void {
        p.is = 0;
        p.cmd = 0;
        p.cr = false;
        p.fr = false;
        p.cr_off = null;
        p.fr_off = null;
        p.busy = 0x7f;
        p.err = 0;
        p.sig = 0xffff_ffff;
        p.det = 0;
        p.sctl = 0;
        p.serr = 0;
        p.ci = 0;
        p.halted = false;
        p.waiting_fis = false;
        p.job_at = null;
        p.ready_at = null;
        p.link_at = null;
        if (!self.staggered) {
            p.cmd = 2;
            self.comreset(p);
        }
    }

    fn comreset(self: *Chip, p: *Port) void {
        p.resets += 1;
        p.det = 0;
        p.busy = 0x7f;
        p.ready_at = null;
        p.waiting_fis = false;
        p.job_at = null;
        p.parked = false;
        p.link_at = if (p.kind == .empty or p.lost) null else self.now + p.link_after;
    }

    fn stepTime(self: *Chip, us: u64) void {
        self.now += us;
        if (self.reset_done) |at| if (self.now >= at) {
            self.reset_done = null;
            self.ghc &= ~@as(u32, 1);
            for (&self.ports) |*p| self.resetPort(p);
        };
        if (self.bios_lets_go) |at| if (self.now >= at) {
            self.bios_lets_go = null;
            self.bohc &= ~@as(u32, 0x11);
        };
        for (&self.ports) |*p| {
            if (p.cr_off) |at| if (self.now >= at) {
                p.cr_off = null;
                p.cr = false;
            };
            if (p.fr_off) |at| if (self.now >= at) {
                p.fr_off = null;
                p.fr = false;
            };
            if (p.kind == .empty) continue;
            if (p.link_at) |at| if (self.now >= at) {
                p.link_at = null;
                p.det = 3;
                p.busy = 0x80;
                p.serr |= (1 << 26) | (1 << 16); // DIAG.X, DIAG.N
                if (p.kind != .silent) p.ready_at = self.now + p.spin_after;
            };
            if (p.ready_at) |at| if (self.now >= at) {
                p.ready_at = null;
                p.waiting_fis = true;
            };
            // (the first FIS: taken once DIAG.X is clear)
            if (p.waiting_fis and p.serr & (1 << 26) == 0) {
                p.waiting_fis = false;
                p.busy = if (p.kind == .optical) 0 else 0x50;
                p.err = 1;
                p.sig = switch (p.kind) {
                    .optical => 0xeb14_0101,
                    .multiplier => 0x9669_0101,
                    else => 0x0000_0101,
                };
            }
            // (nothing is sent to a drive that is not ready)
            if (p.job_at) |at| if (self.now >= at and p.busy & 0x88 == 0) {
                p.job_at = null;
                self.work(p);
            };
        }
    }

    pub fn nowUs(self: *Chip) u64 {
        self.stepTime(1);
        return self.now;
    }
    pub fn delay(self: *Chip, us: u64) void {
        self.stepTime(us);
    }
    pub fn relax(self: *Chip) void {
        self.stepTime(50);
    }
    pub fn barrier(_: *Chip) void {}
    pub fn stopDma(self: *Chip) void {
        self.dma_stopped = true;
    }

    fn reported(p: *const Port) u32 {
        var v = p.is;
        if (p.serr & (1 << 26) != 0) v |= 1 << 6;
        if (p.serr & (1 << 16) != 0) v |= 1 << 22;
        return v;
    }

    pub fn read32(self: *Chip, at: u32) u32 {
        self.stepTime(1);
        if (self.dead) return 0xffff_ffff;
        if (at >= 0x100 and at < 0x100 + 32 * 0x80 and self.remap != 0 and at >= 0x800) return self.hidden(at);
        if (at >= 0x100) {
            const p = self.port(at) orelse return 0;
            return switch (at & 0x7f) {
                0x00 => @truncate(p.clb),
                0x04 => @truncate(p.clb >> 32),
                0x08 => @truncate(p.fb),
                0x0c => @truncate(p.fb >> 32),
                0x10 => reported(p),
                0x14 => 0,
                0x18 => p.cmd | (@as(u32, @intFromBool(p.cr)) << 15) | (@as(u32, @intFromBool(p.fr)) << 14) | (@as(u32, @intFromBool(p.external)) << 21) | (@as(u32, @intFromBool(p.hot_plug)) << 18) | 4,
                0x20 => (@as(u32, p.err) << 8) | p.busy,
                0x24 => p.sig,
                0x28 => if (p.det == 3) 0x133 else p.det,
                0x2c => p.sctl,
                0x30 => p.serr,
                0x38 => p.ci,
                else => blk: {
                    self.fault("a read of a port register it does not have", at);
                    break :blk 0;
                },
            };
        }
        return switch (at) {
            0x00 => (@as(u32, @intFromBool(self.wide)) << 31) | (@as(u32, @intFromBool(self.staggered)) << 27) | (1 << 18) | (31 << 8) | @as(u32, self.np),
            0x04 => self.ghc,
            0x0c => self.implemented,
            0x10 => self.version,
            0x24 => @intFromBool(self.has_handoff),
            0x28 => self.bohc,
            0xa4 => @intFromBool(self.remap != 0),
            else => blk: {
                self.fault("a read of a register it does not have", at);
                break :blk 0;
            },
        };
    }

    fn hidden(self: *Chip, at: u32) u32 {
        if (at == 0x800) return self.remap;
        if (at == 0x880 or at == 0x900 or at == 0x980) return 0x010802;
        return 0;
    }

    fn port(self: *Chip, at: u32) ?*Port {
        const n = (at - 0x100) / 0x80;
        if (n >= 32 or (self.implemented >> @intCast(n)) & 1 == 0) {
            self.fault("a port that is not implemented", at);
            return null;
        }
        if (self.ghc & (1 << 31) == 0) self.fault("a port before GHC.AE is set", at);
        if (self.ghc & 1 != 0) self.fault("a port during the controller's reset", at);
        if (self.has_handoff and self.bohc & 1 != 0 and !self.bios_never) self.fault("a port the firmware still owns", at);
        return &self.ports[n];
    }

    pub fn write32(self: *Chip, at: u32, v: u32) void {
        self.stepTime(1);
        if (self.dead) return;
        if (at < 0x100) return switch (at) {
            0x04 => {
                if (v & (1 << 31) == 0 and v != 0) self.fault("GHC.AE cleared with other bits set", v);
                if (v & 2 != 0) self.fault("interrupts asked for", v);
                self.ghc = (self.ghc & 1) | (v & (1 << 31));
                if (v & 1 != 0) {
                    if (self.has_handoff and self.bohc & 1 != 0 and !self.bios_never) self.fault("a reset while the firmware owns it", v);
                    self.hba_resets += 1;
                    self.ghc |= 1;
                    // (AE is reset too)
                    self.ghc &= ~@as(u32, 1 << 31);
                    if (self.forgets_ports) self.implemented = 0;
                    if (!self.reset_hangs) self.reset_done = self.now + 5_000;
                }
            },
            0x0c => self.implemented = v, // (loaded by the BIOS)
            0x28 => {
                if (!self.has_handoff) self.fault("BOHC without CAP2.BOH", v);
                if (v & 2 != 0 and self.bohc & 2 == 0) {
                    self.bohc |= 2;
                    if (self.bohc & 1 != 0) {
                        if (self.bios_busy) self.bohc |= 0x10;
                        if (!self.bios_never) self.bios_lets_go = self.now + self.bios_after;
                    }
                }
            },
            else => self.fault("a write to a register that takes none", at),
        };
        const p = self.port(at) orelse return;
        switch (at & 0x7f) {
            0x00 => {
                if (p.cr or p.cmd & 1 != 0) self.fault("the command list moved while running", v);
                if (v & 0x3ff != 0) self.fault("a command list that is not 1 KiB aligned", v);
                p.clb = (p.clb & ~@as(u64, 0xffff_ffff)) | v;
            },
            0x08 => {
                if (p.fr or p.cmd & 16 != 0) self.fault("the FIS area moved while receiving", v);
                if (v & 0xff != 0) self.fault("a FIS area that is not 256 bytes aligned", v);
                p.fb = (p.fb & ~@as(u64, 0xffff_ffff)) | v;
            },
            0x04, 0x0c => {
                if (!self.wide) self.fault("upper address bits on a 32-bit controller", v);
                const x = if (at & 0x7f == 4) &p.clb else &p.fb;
                x.* = (x.* & 0xffff_ffff) | (@as(u64, v) << 32);
            },
            0x10 => p.is &= ~v,
            0x14 => if (v != 0) self.fault("interrupts asked for", v),
            0x18 => self.portCommand(p, v),
            0x2c => {
                if (p.cmd & 1 != 0) self.fault("PxSCTL changed while started", v);
                if (v & 0xf == 1 and p.sctl & 0xf == 0) {
                    p.cr = false;
                    p.cr_off = null;
                    p.stuck = false;
                    p.reset_since = self.now;
                    p.link_at = null;
                    p.ready_at = null;
                    p.det = 0;
                    p.busy = 0x7f;
                    p.waiting_fis = false;
                } else if (v & 0xf == 0 and p.sctl & 0xf == 1) {
                    if (self.now - p.reset_since < 1_000) self.fault("a COMRESET shorter than a millisecond", self.now - p.reset_since);
                    self.comreset(p);
                }
                p.sctl = v;
            },
            0x30 => p.serr &= ~v,
            0x38 => {
                if (p.cmd & 1 == 0 or !p.cr) self.fault("a command issued while stopped", v);
                if (v != 1) self.fault("a slot that is not 0", v);
                if (p.ci != 0) self.fault("a slot issued twice", v);
                p.ci |= v;
                if (!p.halted) p.job_at = self.now + 90;
            },
            else => self.fault("a write to a port register that takes none", at),
        }
    }

    fn portCommand(self: *Chip, p: *Port, v: u32) void {
        const started = v & 1 != 0 and p.cmd & 1 == 0;
        const stopped = v & 1 == 0 and p.cmd & 1 != 0;
        if (started) {
            if (v & 16 == 0 or (p.cmd & 16 == 0 and v & 16 == 0)) self.fault("started without FIS receive", v);
            if (p.cr) self.fault("started before it stopped", v);
            if (p.busy & 0x88 != 0) self.fault("started while the drive is busy", p.busy);
            if (p.det != 3) self.fault("started without a drive", p.det);
            if (p.clb == 0) self.fault("started without a command list", 0);
            p.cr = true;
            p.halted = false;
        }
        if (stopped) {
            p.ci = 0;
            p.job_at = null;
            if (!p.stuck) p.cr_off = self.now + 200;
        }
        if (v & 16 == 0 and p.cmd & 16 != 0) {
            if (p.cr or v & 1 != 0) self.fault("FIS receive stopped while started", v);
            p.fr_off = self.now + 200;
        }
        if (v & 16 != 0 and p.cmd & 16 == 0) {
            if (p.fb == 0) self.fault("FIS receive without its area", 0);
            _ = self.dma(p.fb, 256);
            if (p.fr) self.fault("FIS receive started before it stopped", v);
            p.fr = true;
        }
        if (v & (3 << 26) != 0) self.fault("link power saving asked for", v);
        if (v & 8 != 0) self.fault("a command list override at the wrong time", v);
        if (v & 2 != 0 and p.cmd & 2 == 0) self.comreset(p);
        if (!self.staggered and v & 2 == 0) {
            p.cmd = (v & 0x11) | 2;
        } else p.cmd = v & 0x13;
    }

    // ── Commands ────────────────────────────────────────────────────────

    fn finish(p: *Port, err: u8, status: u8) void {
        p.err = err;
        p.busy = status;
        if (status & 1 != 0) {
            p.is |= 1 << 30;
            p.halted = true; // (CI stays: ERR:Fatal)
        } else p.ci = 0;
    }

    fn work(self: *Chip, p: *Port) void {
        const h = self.dma(p.clb, 32) orelse return;
        const w = struct {
            fn at(b: []u8, i: usize) u32 {
                return std.mem.readInt(u32, b[i * 4 ..][0..4], .little);
            }
        }.at;
        const flags = w(h, 0);
        if (flags & 0x1f != 5) self.fault("a command FIS that is not 5 words", flags);
        if (flags & 0xffa0 != 0) self.fault("header bits that are not for a disk", flags);
        if (w(h, 1) != 0) self.fault("PRDBC that software did not clear", w(h, 1));
        const table_at = (@as(u64, w(h, 3)) << 32) | w(h, 2);
        if (table_at & 0x7f != 0) self.fault("a command table that is not 128 bytes aligned", table_at);
        const regions = flags >> 16;
        const c = self.dma(table_at, 0x80 + regions * 16) orelse return;
        if (c[0] != 0x27 or c[1] != 0x80) self.fault("not a register FIS with a command", w(c, 0));
        if (c[15] != 0 or w(c, 4) != 0) self.fault("control or reserved bytes set", w(c, 3));
        const code = c[2];
        p.commands += 1;
        p.last_code = code;
        if (p.swallow > 0) {
            p.swallow -= 1;
            p.busy = 0xd0;
            if (self.swap_on_swallow) |s| {
                p.serial = s;
                @memset(p.medium, 0xee);
                @memset(p.cache, 0xee);
            }
            return;
        }
        if (p.link_errors > 0) {
            p.link_errors -= 1;
            p.is |= 1 << 27;
            p.serr |= (1 << 21) | (1 << 9);
            p.busy = 0xd0;
            p.halted = true;
            return;
        }
        if (p.fail.times > 0 and (p.fail.code == 0 or p.fail.code == code)) {
            p.fail.times -= 1;
            return finish(p, p.fail.err, p.fail.status);
        }
        const count = (@as(u16, c[13]) << 8) | c[12];
        p.last_count = count;
        const long = (@as(u64, c[10]) << 40) | (@as(u64, c[9]) << 32) | (@as(u64, c[8]) << 24) | (@as(u64, c[6]) << 16) | (@as(u64, c[5]) << 8) | c[4];
        const short = (@as(u64, c[7] & 0xf) << 24) | (@as(u64, c[6]) << 16) | (@as(u64, c[5]) << 8) | c[4];
        const unit = @as(usize, 1) << p.shift;
        const write = code == 0x35 or code == 0xca;
        if ((flags >> 6) & 1 != @intFromBool(write)) self.fault("the header's direction is not the command's", flags);
        switch (code) {
            0xec => {
                var id: [512]u8 = undefined;
                self.identify(p, &id);
                if (self.move(p, h, c, regions, &id, 512)) finish(p, 0, 0x50);
            },
            0xef => {
                if (regions != 0) self.fault("SET FEATURES with data", regions);
                if (c[3] != 3) self.fault("a feature nobody needs", c[3]);
                p.mode = count;
                finish(p, 0, 0x50);
            },
            0xe7, 0xea => {
                if (code == 0xea and !p.long) return finish(p, 4, 0x51);
                p.flushes += 1;
                @memcpy(p.medium, p.cache);
                finish(p, 0, 0x50);
            },
            0xe0 => {
                p.parks += 1;
                p.parked = true;
                @memcpy(p.medium, p.cache);
                finish(p, 0, 0x50);
            },
            0x25, 0x35, 0xc8, 0xca => {
                const wide = code == 0x25 or code == 0x35;
                if (wide and !p.long) return finish(p, 4, 0x51);
                if (c[7] & 0x40 == 0) self.fault("not a block address", c[7]);
                if (wide and c[7] & 0xf != 0) self.fault("low device bits of a 48-bit command", c[7]);
                if (!wide and (c[8] | c[9] | c[10] | c[13]) != 0) self.fault("high bytes of a 28-bit command", w(c, 2));
                const lba = if (wide) long else short;
                const n: usize = if (wide) (if (count == 0) 65536 else count) else if (count == 0) 256 else count;
                if (lba + n > p.blocks) return finish(p, 0x10, 0x51);
                if (write) p.writes += 1;
                if (self.blocks(p, h, c, regions, lba, n * unit, write)) finish(p, 0, 0x50);
            },
            else => {
                self.fault("a command nobody needs", code);
                finish(p, 4, 0x51);
            },
        }
    }

    /// The regions' bytes, one after another; `at` in the transfer.
    fn region(self: *Chip, c: []u8, regions: u32, at: usize) ?[]u8 {
        var from: usize = 0;
        for (0..regions) |i| {
            const e = c[0x80 + i * 16 ..][0..16];
            const base = std.mem.readInt(u64, e[0..8], .little);
            const len = @as(usize, std.mem.readInt(u32, e[12..16], .little) & 0x3f_ffff) + 1;
            if (base & 1 != 0) self.fault("a data address that is odd", base);
            if (len & 1 != 0) self.fault("a byte count that is odd", len);
            if (at < from + len) return self.dma(base + (at - from), len - (at - from));
            from += len;
        }
        return null;
    }

    fn ended(p: *Port, h: []u8, len: usize) void {
        var n: u32 = @intCast(len);
        if (p.short > 0) {
            p.short -= 1;
            n -= 2;
        }
        std.mem.writeInt(u32, h[4..8], n, .little);
    }

    fn move(self: *Chip, p: *Port, h: []u8, c: []u8, regions: u32, from: []const u8, len: usize) bool {
        const to = self.region(c, regions, 0) orelse {
            self.fault("no room for the data", len);
            return false;
        };
        if (to.len != len) self.fault("a region that is not the command's length", to.len);
        @memcpy(to[0..len], from[0..len]);
        ended(p, h, len);
        return true;
    }

    pub const pattern = @import("nvme_fake.sig").Drive.pattern;

    fn blocks(self: *Chip, p: *Port, h: []u8, c: []u8, regions: u32, lba: u64, len: usize, write: bool) bool {
        const unit = @as(usize, 1) << p.shift;
        var done: usize = 0;
        while (done < len) {
            const mem = self.region(c, regions, done) orelse {
                self.fault("less room than the command moves", len);
                p.is |= 1 << 24;
                return false;
            };
            if (mem.len > len - done) self.fault("more room than the command moves", mem.len);
            const k = @min(mem.len, len - done);
            for (mem[0..k], done..) |*b, i| {
                const l = lba + i / unit;
                const o = i % unit;
                const edge: ?usize = if (l < EDGE) @intCast(l) else if (l >= p.blocks - EDGE) @intCast(EDGE + l - (p.blocks - EDGE)) else null;
                if (edge) |e| {
                    const kept = &p.cache[e * unit + o];
                    if (write) kept.* = b.* else b.* = kept.*;
                } else if (write) {
                    self.fault("a write to the middle of the disk", l);
                    return false;
                } else b.* = pattern(l, o);
            }
            done += k;
        }
        ended(p, h, len);
        return true;
    }

    fn identify(self: *Chip, p: *Port, out: *[512]u8) void {
        _ = self;
        var w: [256]u16 = @splat(0);
        w[0] = if (p.removable) 0x00c0 else 0x0040;
        putText(w[10..20], p.serial);
        putText(w[23..27], "EXT0100Q");
        putText(w[27..47], p.model);
        w[49] = 0x0f00;
        w[53] = 7;
        const small = @min(p.blocks, 0x0fff_ffff);
        w[60] = @truncate(small);
        w[61] = @truncate(small >> 16);
        w[82] = 0x746b;
        w[83] = 0x7101 | @as(u16, if (p.long) 0x2400 else 0);
        w[84] = 0x4163;
        w[85] = 0x7449 | @as(u16, if (p.cached) 0x20 else 0);
        w[86] = if (p.long) 0x3401 else 0x1001;
        w[87] = 0x4163;
        w[88] = 0x007f;
        if (p.long) for (0..4) |i| {
            w[100 + i] = @truncate(p.blocks >> @intCast(16 * i));
        };
        if (p.shift != 9) {
            w[106] = 0x5000;
            w[117] = @truncate((@as(u32, 1) << @intCast(p.shift)) / 2);
        } else {
            w[106] = 0x6003; // (512-byte blocks on 4 KiB sectors)
        }
        w[128] = if (p.locked) 0x0007 else 0x0001;
        w[217] = if (p.rotating) 7200 else 1;
        for (w, 0..) |v, i| std.mem.writeInt(u16, out[i * 2 ..][0..2], v, .little);
    }
    fn putText(to: []u16, s: []const u8) void {
        for (to, 0..) |*x, i| {
            const a: u16 = if (2 * i < s.len) s[2 * i] else ' ';
            const b: u16 = if (2 * i + 1 < s.len) s[2 * i + 1] else ' ';
            x.* = (a << 8) | b;
        }
    }
};
