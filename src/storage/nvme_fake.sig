//! A pretend NVMe drive for tests, written from the NVM Express base
//! specification 1.4c and not from the driver. It keeps the registers' rules
//! (3.1), reads commands and PRP entries out of memory by itself, holds back
//! what a volatile write cache would lose, and keeps the first thing done
//! wrong in `wrong`.
const std = @import("std");

pub const Drive = struct {
    /// What the drive adds to the processor's addresses.
    pub const BUS: u64 = 0x12_0000_0000;
    /// Blocks kept at each end of a namespace; between them, reads answer a
    /// pattern and writes are a mistake.
    pub const EDGE = 128;

    pub const Space = struct {
        blocks: u64 = 0,
        shift: u6 = 9,
        metadata: u16 = 0,
        /// Its format's place in the list of formats.
        format: u4 = 0,
        protected: bool = false,
        /// Two edges of the cache's view, then the medium's.
        cache: []u8 = &.{},
        medium: []u8 = &.{},
        /// A namespace that exists but is not attached.
        inactive: bool = false,
    };
    const Queue = struct { made: bool = false, base: u64 = 0, size: u32 = 0, head: u32 = 0, tail: u32 = 0, phase: u1 = 1, cq: u16 = 0, taken: u32 = 0 };
    const Job = struct { at: u64, q: usize };

    ram: []align(4096) u8,
    /// What the drive adds to a memory address (0: as the processor's).
    bus: u64 = BUS,
    spaces: [3]Space = @splat(.{}),
    wrong: ?[]const u8 = null,
    detail: u64 = 0,
    now: u64 = 5_000,

    // What it is.
    mqes: u16 = 63,
    to: u8 = 4,
    dstrd: u4 = 0,
    mpsmin: u4 = 0,
    css: u8 = 1,
    version: u32 = 0x0001_0400,
    mdts: u8 = 5,
    vwc: u8 = 7,
    rtd3e: u32 = 100_000,
    sqes: u8 = 0x66,
    kind: u8 = 1,
    model: []const u8 = "WDC PC SN530 SDBPNPZ-512G-1002",
    serial: []const u8 = "21091A800123",

    // Registers.
    cc: u32 = 0,
    rdy: bool = false,
    shst: u2 = 0,
    fatal: bool = false,
    aqa: u32 = 0,
    asq: u64 = 0,
    acq: u64 = 0,
    change_at: ?u64 = null,
    shutdown_at: ?u64 = null,
    subs: [3]Queue = @splat(.{}),
    comps: [3]Queue = @splat(.{}),
    job: ?Job = null,

    // How long it takes.
    ready_after: u64 = 30_000,
    shutdown_after: u64 = 200_000,
    latency: u64 = 80,

    // What goes wrong, on request.
    dead: bool = false,
    never_ready: bool = false,
    never_stops: bool = false,
    never_shuts_down: bool = false,
    /// So many of the next I/O commands are never answered.
    swallow: u32 = 0,
    swallow_admin: u32 = 0,
    /// It breaks down at the next I/O command.
    break_down: bool = false,
    refuse: struct { opcode: u8 = 0, io: bool = true, status: u15 = 0, times: u32 = 0 } = .{},
    /// A completion nobody asked for comes first.
    stray: bool = false,
    list_unsupported: bool = false,

    // What happened.
    resets: u32 = 0,
    commands: u32 = 0,
    writes: u32 = 0,
    flushes: u32 = 0,
    shutdowns: u32 = 0,
    dma_stopped: bool = false,
    last_blocks: u32 = 0,
    asked_queues: bool = false,

    pub fn memory(self: *Drive, data_pages: u32) @import("nvme.sig").Memory {
        return .{ .base = @intFromPtr(self.ram.ptr), .data_pages = data_pages, .bus = self.bus };
    }

    fn fault(self: *Drive, why: []const u8, detail: u64) void {
        if (self.wrong != null) return;
        self.wrong = why;
        self.detail = detail;
    }

    /// The power goes without a word: what the cache held is lost.
    pub fn powerCut(self: *Drive) void {
        for (&self.spaces) |*s| @memcpy(s.cache, s.medium);
        self.lose();
    }
    /// The power goes after a clean shutdown (or a machine's sleep).
    fn lose(self: *Drive) void {
        self.cc = 0;
        self.rdy = false;
        self.shst = 0;
        self.fatal = false;
        self.change_at = null;
        self.shutdown_at = null;
        self.asq = 0;
        self.acq = 0;
        self.aqa = 0;
        self.dropQueues();
    }
    fn dropQueues(self: *Drive) void {
        self.subs = @splat(.{});
        self.comps = @splat(.{});
        self.job = null;
        self.asked_queues = false;
    }

    fn persist(self: *Drive) void {
        for (&self.spaces) |*s| @memcpy(s.medium, s.cache);
    }

    // ── Memory as the drive reaches it ──────────────────────────────────

    fn dma(self: *Drive, at: u64, len: usize) ?[]u8 {
        const base = @intFromPtr(self.ram.ptr) + self.bus;
        if (self.dma_stopped or at < base or at - base > self.ram.len or len > self.ram.len - (at - base)) {
            self.fault("memory that is not its own", at);
            return null;
        }
        return self.ram[@intCast(at - base)..][0..len];
    }

    // ── Registers ───────────────────────────────────────────────────────

    fn stepTime(self: *Drive, us: u64) void {
        self.now += us;
        if (self.change_at) |t| if (self.now >= t) {
            self.change_at = null;
            if (self.cc & 1 != 0) {
                if (!self.never_ready) self.rdy = true;
            } else if (!self.never_stops) {
                self.rdy = false;
                self.shst = 0;
                self.fatal = false;
            }
        };
        if (self.shutdown_at) |t| if (self.now >= t) {
            self.shutdown_at = null;
            self.persist();
            self.shst = 2;
        };
        if (self.job) |j| if (self.now >= j.at) {
            self.job = null;
            self.work(j.q);
        };
    }

    pub fn nowUs(self: *Drive) u64 {
        self.stepTime(1);
        return self.now;
    }
    pub fn delay(self: *Drive, us: u64) void {
        self.stepTime(us);
    }
    pub fn relax(self: *Drive) void {
        self.stepTime(40);
    }
    pub fn barrier(_: *Drive) void {}
    pub fn stopDma(self: *Drive) void {
        self.dma_stopped = true;
    }

    pub fn read32(self: *Drive, at: u32) u32 {
        self.stepTime(1);
        if (self.dead) return 0xffff_ffff;
        return switch (at) {
            0x00 => @as(u32, self.mqes) | (1 << 16) | (@as(u32, self.to) << 24),
            0x04 => @as(u32, self.dstrd) | (@as(u32, self.css) << 5) | (@as(u32, self.mpsmin) << 16) | (@as(u32, 4) << 20),
            0x08 => self.version,
            0x14 => self.cc,
            0x1c => @as(u32, @intFromBool(self.rdy)) | (@as(u32, @intFromBool(self.fatal)) << 1) | (@as(u32, self.shst) << 2),
            0x24 => self.aqa,
            0x28 => @truncate(self.asq),
            0x2c => @truncate(self.asq >> 32),
            0x30 => @truncate(self.acq),
            0x34 => @truncate(self.acq >> 32),
            else => blk: {
                self.fault("a read of a register it does not have", at);
                break :blk 0;
            },
        };
    }

    pub fn write32(self: *Drive, at: u32, v: u32) void {
        self.stepTime(1);
        if (self.dead) return;
        switch (at) {
            0x14 => self.configure(v),
            0x24, 0x28, 0x2c, 0x30, 0x34 => {
                if (self.cc & 1 != 0) self.fault("an admin queue register changed while enabled", at);
                switch (at) {
                    0x24 => self.aqa = v,
                    0x28 => self.asq = (self.asq & ~@as(u64, 0xffff_ffff)) | v,
                    0x2c => self.asq = (self.asq & 0xffff_ffff) | (@as(u64, v) << 32),
                    0x30 => self.acq = (self.acq & ~@as(u64, 0xffff_ffff)) | v,
                    else => self.acq = (self.acq & 0xffff_ffff) | (@as(u64, v) << 32),
                }
                if ((at == 0x28 or at == 0x30) and v & 0xfff != 0) self.fault("an admin queue that is not page aligned", v);
            },
            else => if (at >= 0x1000) self.doorbell(at - 0x1000, v) else self.fault("a write to a register that takes none", at),
        }
    }

    fn configure(self: *Drive, v: u32) void {
        const was = self.cc;
        if (was & 1 != 0 and v & 1 != 0 and (was ^ v) & 0x3ff0 != 0) self.fault("CC.MPS, CSS or AMS changed while enabled", v);
        if (v & 0xff00_000e != 0) self.fault("reserved bits of CC", v);
        self.cc = v;
        if (was & 1 == 0 and v & 1 != 0) {
            if (self.rdy) self.fault("enabled before RDY was 0", v);
            if ((v >> 7) & 0xf < self.mpsmin) self.fault("a page size it does not have", v);
            const sq = (self.aqa & 0xfff) + 1;
            const cq = ((self.aqa >> 16) & 0xfff) + 1;
            if (sq < 2 or cq < 2 or self.asq == 0 or self.acq == 0) self.fault("enabled without admin queues", self.aqa);
            self.dropQueues();
            self.subs[0] = .{ .made = true, .base = self.asq, .size = sq };
            self.comps[0] = .{ .made = true, .base = self.acq, .size = cq };
            // Every phase tag is to be 0 before the enable.
            if (self.dma(self.acq, cq * 16)) |b| for (0..cq) |i| {
                if (b[i * 16 + 14] & 1 != 0) self.fault("an admin completion queue that was not cleared", i);
            };
            self.change_at = self.now + self.ready_after;
        } else if (was & 1 != 0 and v & 1 == 0) {
            if (!self.rdy and !self.fatal and !self.never_ready) self.fault("disabled before RDY was 1", v);
            self.resets += 1;
            self.dropQueues();
            self.shutdown_at = null;
            self.change_at = self.now + self.ready_after;
        }
        if ((v >> 14) & 3 != 0 and (was >> 14) & 3 == 0) {
            if ((v >> 14) & 3 != 1) self.fault("an abrupt shutdown", v);
            for (self.subs[1..], self.comps[1..]) |s, c| if (s.made or c.made) self.fault("a shutdown with its I/O queues still there", v);
            self.shutdowns += 1;
            self.shst = 1;
            if (!self.never_shuts_down) self.shutdown_at = self.now + self.shutdown_after;
        }
    }

    fn doorbell(self: *Drive, at: u32, v: u32) void {
        const stride = @as(u32, 4) << self.dstrd;
        if (at % stride != 0) return self.fault("a doorbell between doorbells", at);
        const n = at / stride;
        if (n / 2 >= 3) return self.fault("a doorbell of no queue", at);
        if (!self.rdy or self.cc & 1 == 0) return self.fault("a doorbell while not ready", at);
        if (self.shst != 0) return self.fault("a command after the shutdown", at);
        const q = n / 2;
        if (n % 2 == 1) {
            const c = &self.comps[q];
            if (!c.made or v >= c.size) return self.fault("a completion doorbell out of range", v);
            const freed = (v + c.size - c.head) % c.size;
            if (freed == 0 or freed > c.taken) return self.fault("a completion doorbell past what was posted", v);
            c.head = v;
            c.taken -= freed;
            return;
        }
        const s = &self.subs[q];
        if (!s.made or v >= s.size) return self.fault("a submission doorbell out of range", v);
        if (v == s.tail) return self.fault("a submission doorbell with nothing new", v);
        s.tail = v;
        if (self.job == null) self.job = .{ .at = self.now + self.latency, .q = q };
    }

    // ── Commands ────────────────────────────────────────────────────────

    const OK: u15 = 0;
    const DNR: u15 = 0x4000;

    fn work(self: *Drive, q: usize) void {
        const s = &self.subs[q];
        if (!s.made or s.head == s.tail) return;
        const raw = self.dma(s.base + s.head * 64, 64) orelse return;
        var w: [16]u32 = undefined;
        for (&w, 0..) |*x, i| x.* = std.mem.readInt(u32, raw[i * 4 ..][0..4], .little);
        s.head = (s.head + 1) % s.size;
        if (s.head != s.tail) self.job = .{ .at = self.now + self.latency, .q = q };
        self.commands += 1;
        const opcode: u8 = @truncate(w[0]);
        if (w[0] & 0xff00 != 0) self.fault("a fused command, or SGLs", w[0]);
        if (w[0] >> 16 == 0xffff) self.fault("the command identifier FFFFh", w[0]);
        if (w[2] | w[3] | w[4] | w[5] | w[13] | w[14] | w[15] != 0) self.fault("reserved words that are not 0", opcode);
        const swallow = if (q == 0) &self.swallow_admin else &self.swallow;
        if (swallow.* > 0) {
            swallow.* -= 1;
            return;
        }
        if (q != 0 and self.break_down) {
            self.break_down = false;
            self.fatal = true;
            return;
        }
        var result: u32 = 0;
        var status: u15 = undefined;
        if (self.refuse.times > 0 and self.refuse.opcode == opcode and self.refuse.io == (q != 0)) {
            self.refuse.times -= 1;
            status = self.refuse.status;
        } else status = if (q == 0) self.adminCommand(opcode, &w, &result) else self.ioCommand(opcode, &w);
        if (self.stray) {
            self.stray = false;
            self.post(q, @truncate((w[0] >> 16) +% 0x55), 0, OK);
        }
        self.post(q, @truncate(w[0] >> 16), result, status);
    }

    fn post(self: *Drive, q: usize, id: u16, result: u32, status: u15) void {
        const cq = self.subs[q].cq;
        const c = &self.comps[cq];
        if (c.taken + 1 >= c.size) return self.fault("a full completion queue", cq);
        const b = self.dma(c.base + c.tail * 16, 16) orelse return;
        std.mem.writeInt(u32, b[0..4], result, .little);
        std.mem.writeInt(u32, b[4..8], 0, .little);
        std.mem.writeInt(u32, b[8..12], self.subs[q].head | (@as(u32, @intCast(q)) << 16), .little);
        std.mem.writeInt(u32, b[12..16], (@as(u32, status) << 17) | (@as(u32, c.phase) << 16) | id, .little);
        c.taken += 1;
        c.tail += 1;
        if (c.tail == c.size) {
            c.tail = 0;
            c.phase ^= 1;
        }
    }

    fn adminCommand(self: *Drive, opcode: u8, w: *const [16]u32, result: *u32) u15 {
        const prp1 = (@as(u64, w[7]) << 32) | w[6];
        const id = w[10] & 0xffff;
        const size = (w[10] >> 16) + 1;
        switch (opcode) {
            0x06 => {
                if (prp1 & 0xfff != 0 or w[8] | w[9] != 0) self.fault("an Identify whose page is not one page", prp1);
                const out = self.dma(prp1, 4096) orelse return DNR | 0x04;
                @memset(out, 0);
                switch (w[10] & 0xff) {
                    0 => {
                        if (w[1] == 0 or w[1] > 3) return DNR | 0x0b;
                        const s = self.spaces[w[1] - 1];
                        if (s.blocks == 0 or s.inactive) return OK; // (zeros)
                        describeSpace(s, out);
                    },
                    1 => {
                        if (w[1] != 0) self.fault("Identify Controller with a namespace", w[1]);
                        self.describe(out);
                    },
                    2 => {
                        if (self.version < 0x0001_0100 or self.list_unsupported) return DNR | 0x02;
                        var n: usize = 0;
                        for (self.spaces, 1..) |s, i| if (s.blocks != 0 and !s.inactive and i > w[1]) {
                            std.mem.writeInt(u32, out[n * 4 ..][0..4], @intCast(i), .little);
                            n += 1;
                        };
                    },
                    else => return DNR | 0x02,
                }
                return OK;
            },
            0x09 => {
                if (w[10] != 7) return DNR | 0x02;
                if (self.comps[1].made or self.asked_queues) self.fault("the number of queues asked after making them, or twice", 0);
                self.asked_queues = true;
                result.* = 0; // one of each, 0's based
                return OK;
            },
            0x05 => {
                if (id != 1) return DNR | 0x101;
                if (size < 2 or size > @as(u32, self.mqes) + 1) return DNR | 0x102;
                if (w[11] & 1 == 0) return DNR | 0x02; // (CAP.CQR)
                if (w[11] & 2 != 0) self.fault("interrupts asked for", w[11]);
                if (prp1 & 0xfff != 0) return DNR | 0x13;
                if (self.comps[1].made) return DNR | 0x101;
                if ((self.cc >> 20) & 0xf != 4) self.fault("CC.IOCQES is not 16 bytes", self.cc);
                if (self.dma(prp1, size * 16)) |b| for (0..size) |i| {
                    if (b[i * 16 + 14] & 1 != 0) self.fault("a completion queue that was not cleared", i);
                };
                self.comps[1] = .{ .made = true, .base = prp1, .size = size };
                return OK;
            },
            0x01 => {
                if (id != 1) return DNR | 0x101;
                if (size < 2 or size > @as(u32, self.mqes) + 1) return DNR | 0x102;
                const cq = w[11] >> 16;
                if (cq != 1) return DNR | 0x101;
                if (!self.comps[1].made) return DNR | 0x100;
                if (w[11] & 1 == 0) return DNR | 0x02;
                if (prp1 & 0xfff != 0) return DNR | 0x13;
                if ((self.cc >> 16) & 0xf != 6) self.fault("CC.IOSQES is not 64 bytes", self.cc);
                _ = self.dma(prp1, size * 64);
                self.subs[1] = .{ .made = true, .base = prp1, .size = size, .cq = 1 };
                return OK;
            },
            0x00 => {
                if (id != 1 or !self.subs[1].made) return DNR | 0x101;
                self.subs[1] = .{};
                return OK;
            },
            0x04 => {
                if (id != 1 or !self.comps[1].made) return DNR | 0x101;
                if (self.subs[1].made) return DNR | 0x10c;
                self.comps[1] = .{};
                return OK;
            },
            else => {
                self.fault("an admin command nobody needs", opcode);
                return DNR | 0x01;
            },
        }
    }

    fn describe(self: *Drive, out: []u8) void {
        std.mem.writeInt(u16, out[0..2], 0x15b7, .little);
        @memset(out[4..72], ' ');
        @memcpy(out[4..][0..self.serial.len], self.serial);
        @memcpy(out[24..][0..self.model.len], self.model);
        @memcpy(out[64..68], "2106");
        out[77] = self.mdts;
        std.mem.writeInt(u32, out[80..84], self.version, .little);
        std.mem.writeInt(u32, out[88..92], self.rtd3e, .little);
        out[111] = self.kind;
        out[512] = self.sqes;
        out[513] = 0x44;
        std.mem.writeInt(u32, out[516..520], 3, .little);
        out[525] = self.vwc;
    }

    fn describeSpace(s: Space, out: []u8) void {
        std.mem.writeInt(u64, out[0..8], s.blocks, .little);
        std.mem.writeInt(u64, out[8..16], s.blocks, .little);
        out[25] = 3; // four formats
        out[26] = s.format;
        out[99] = @intFromBool(s.protected);
        // (the others are decoys of other sizes)
        for (0..4) |i| {
            const shift: u32 = if (i == s.format) s.shift else if (s.shift == 9) 12 else 9;
            const ms: u32 = if (i == s.format) s.metadata else 8;
            std.mem.writeInt(u32, out[128 + i * 4 ..][0..4], ms | (shift << 16), .little);
        }
    }

    fn ioCommand(self: *Drive, opcode: u8, w: *const [16]u32) u15 {
        if (w[1] == 0 or w[1] > 3 or self.spaces[w[1] - 1].blocks == 0) return DNR | 0x0b;
        const s = &self.spaces[w[1] - 1];
        switch (opcode) {
            0x00 => {
                if (w[10] | w[11] | w[12] != 0) self.fault("a Flush with words that are not 0", 0);
                self.flushes += 1;
                self.persist();
                return OK;
            },
            0x01, 0x02 => {},
            else => {
                self.fault("an I/O command nobody needs", opcode);
                return DNR | 0x01;
            },
        }
        const lba = (@as(u64, w[11]) << 32) | w[10];
        const n = (w[12] & 0xffff) + 1;
        const unit = @as(usize, 1) << s.shift;
        self.last_blocks = n;
        if (w[12] & 0xffff_0000 != 0) self.fault("FUA, protection or a limited retry", w[12]);
        if (lba >= s.blocks or n > s.blocks - lba) return DNR | 0x80;
        const len = n * unit;
        if (self.mdts != 0 and len > @as(usize, 4096) << @intCast(self.mdts)) {
            self.fault("a transfer larger than MDTS", len);
            return DNR | 0x02;
        }
        if (opcode == 1 and s.protected) return DNR | 0x20;
        if (opcode == 1) self.writes += 1;
        // The data, page by page as its PRP entries say (4.3).
        const prp1 = (@as(u64, w[7]) << 32) | w[6];
        const prp2 = (@as(u64, w[9]) << 32) | w[8];
        if (prp1 & 3 != 0) return DNR | 0x13;
        var done: usize = 0;
        const first = @min(len, 4096 - (prp1 & 0xfff));
        if (!self.piece(s, opcode, lba, done, prp1, first)) return 0x04;
        done = first;
        if (done == len) {
            if (prp2 != 0) self.fault("a second PRP entry that is not used", prp2);
            return OK;
        }
        if (len - done <= 4096) {
            if (prp2 & 0xfff != 0) return DNR | 0x13;
            return if (self.piece(s, opcode, lba, done, prp2, len - done)) OK else 0x04;
        }
        if (prp2 & 7 != 0) return DNR | 0x13;
        var list = prp2;
        while (done < len) {
            const raw = self.dma(list, 8) orelse return 0x04;
            const e = std.mem.readInt(u64, raw[0..8], .little);
            const left = len - done;
            if (list & 0xfff == 0xff8 and left > 4096) { // (the next list)
                if (e & 0xfff != 0) return DNR | 0x13;
                list = e;
                continue;
            }
            if (e & 0xfff != 0) return DNR | 0x13;
            const k = @min(left, 4096);
            if (!self.piece(s, opcode, lba, done, e, k)) return 0x04;
            done += k;
            list += 8;
        }
        return OK;
    }

    /// What a block nobody wrote reads as.
    pub fn pattern(lba: u64, at: usize) u8 {
        return @truncate(((lba *% 0x9e37_79b9_7f4a_7c15) >> 24) +% at *% 7);
    }

    fn piece(self: *Drive, s: *Space, opcode: u8, lba: u64, at: usize, address: u64, len: usize) bool {
        const mem = self.dma(address, len) orelse return false;
        const unit = @as(usize, 1) << s.shift;
        for (mem, at..) |*b, i| {
            const l = lba + i / unit;
            const o = i % unit;
            const edge: ?usize = if (l < EDGE) @intCast(l) else if (l >= s.blocks - EDGE) @intCast(EDGE + l - (s.blocks - EDGE)) else null;
            if (edge) |e| {
                const kept = &s.cache[e * unit + o];
                if (opcode == 1) kept.* = b.* else b.* = kept.*;
            } else {
                if (opcode == 1) {
                    self.fault("a write to the middle of the disk", l);
                    return false;
                }
                b.* = pattern(l, o);
            }
        }
        return true;
    }
};
