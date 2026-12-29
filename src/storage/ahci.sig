//! SATA drives behind an AHCI controller, polled: one command at a time on
//! each port, data through a buffer of its own (the caller's may be
//! anywhere). Written from the Serial ATA AHCI specification 1.3.1 (section
//! numbers are that document's) and the ATA command set (ACS).
//!
//! Hard disks and SSDs only: optical drives (ATAPI), port multipliers and
//! drives on external connectors are left alone. Every wait has a limit; a
//! command that is not answered ends in a port reset and is tried once more,
//! and after that the drive is given up on.
//!
//! Not thread-safe: the owner locks.
const std = @import("std");
const block = @import("block.sig");

pub const Error = error{
    /// The registers read all ones: the controller is not on the bus.
    Gone,
    Timeout,
    /// The link failed (a cable, a drive that left).
    Link,
    /// The drive ended a command with an error (`last_error`).
    Refused,
    Unsupported,
    /// After a restart it is another drive.
    Changed,
    BadRequest,
};

/// The controller's registers (3.1) and each port's (3.3).
pub const reg = struct {
    pub const CAP = 0x00;
    pub const GHC = 0x04;
    pub const PI = 0x0c;
    pub const VS = 0x10;
    pub const CAP2 = 0x24;
    pub const BOHC = 0x28;
    /// Intel: NVMe drives the firmware's RAID setting hides behind this
    /// controller (Linux's include/linux/ahci-remap.h has the facts).
    pub const REMAP_FLAG = 0xa4;
    pub const REMAP_CAP = 0x800;
    pub const REMAP_CLASS = 0x880;

    pub const PORTS = 0x100;
    pub const CLB = 0x00;
    pub const CLBU = 0x04;
    pub const FB = 0x08;
    pub const FBU = 0x0c;
    pub const IS = 0x10;
    pub const IE = 0x14;
    pub const CMD = 0x18;
    pub const TFD = 0x20;
    pub const SIG = 0x24;
    pub const SSTS = 0x28;
    pub const SCTL = 0x2c;
    pub const SERR = 0x30;
    pub const CI = 0x38;
};
const GHC_AE: u32 = 1 << 31;
const GHC_HR: u32 = 1;
const CAP_S64A: u32 = 1 << 31;
const CMD_ST: u32 = 1;
const CMD_SUD: u32 = 1 << 1;
const CMD_POD: u32 = 1 << 2;
const CMD_CLO: u32 = 1 << 3;
const CMD_FRE: u32 = 1 << 4;
const CMD_FR: u32 = 1 << 14;
const CMD_CR: u32 = 1 << 15;
const CMD_ESP: u32 = 1 << 21;
const CMD_HPCP: u32 = 1 << 18;
/// Link power management by the controller itself (ALPE, ASP).
const CMD_LINK_SAVING: u32 = 3 << 26;
const CMD_ICC: u32 = 0xf << 28;
const CMD_ACTIVE: u32 = 1 << 28;
const IS_TFES: u32 = 1 << 30;
/// Host bus fatal, host bus data and interface fatal errors, overflow.
const IS_BROKEN: u32 = 0x3900_0000;
const IS_LINK: u32 = (1 << 27) | (1 << 22) | IS_CAME; // (22: PhyRdy changed)
/// PCS: the drive came anew; it wants a COMRESET (6.2.2.3).
const IS_CAME: u32 = 1 << 6;
/// PxSERR: the link was away (PhyRdy changed) or a drive announced itself.
const SERR_CAME: u32 = (1 << 26) | (1 << 16);
const TFD_BUSY: u32 = 0x88; // BSY, DRQ
const TFD_ERR: u32 = 0x21; // ERR, and DF (the drive's own fault)
/// No Partial, no Slumber: the link stays awake.
const SCTL_AWAKE: u32 = 3 << 8;

const SIG_ATA: u32 = 0x0000_0101;
const SIG_ATAPI: u32 = 0xeb14_0101;

const ata = struct {
    const read_dma_ext = 0x25;
    const write_dma_ext = 0x35;
    const read_dma = 0xc8;
    const write_dma = 0xca;
    const standby_immediate = 0xe0;
    const flush = 0xe7;
    const flush_ext = 0xea;
    const identify = 0xec;
    const set_features = 0xef;
};

/// All a controller can have: its drive may be on any of them.
pub const MAX_PORTS = 32;

/// Memory the controller reads and writes: contiguous, page aligned and
/// below 4 GiB, as the processor sees it. `bus`: what to add for the
/// controller's view.
pub const Memory = struct {
    base: u64,
    data_pages: u32,
    bus: u64 = 0,
    /// A page for each port: its command list, received FISes and one
    /// command table.
    pub const fixed_pages = MAX_PORTS;
    /// One region descriptor holds 4 MiB.
    pub const max_data_pages = 1024;

    pub fn pages(data_pages: u32) u32 {
        return fixed_pages + data_pages;
    }
};
const LIST = 0x000;
const FIS = 0x400;
const TABLE = 0x500;
/// What IDENTIFY answers: apart from the data, which a command that is tried
/// again still needs.
const ANSWER = 0x800;

const ADMIN_US = 10_000_000;
const IO_US = 15_000_000;
const FLUSH_US = 30_000_000;
/// A disk may take this long to spin up.
const SPIN_US = 30_000_000;
const RESTART_US = 40_000_000;

/// `Io`: read32(offset), write32(offset, value) on BAR 5; nowUs();
/// delay(us); relax(); barrier(); stopDma().
pub fn Hba(comptime Io: type) type {
    return struct {
        const Self = @This();

        pub const Drive = struct {
            owner: *Self = undefined,
            /// The port's number, and which of the memory's pages it has.
            port: u5 = 0,
            page: u8 = 0,
            state: enum { none, running, dead } = .none,
            known: bool = false,
            blocks: u64 = 0,
            shift: u5 = 9,
            max_bytes: u32 = 0,
            long: bool = false, // 48-bit addresses
            cached: bool = false,
            rotating: bool = false,
            /// Its port says it can be unplugged while running.
            hot_plug: bool = false,
            /// Written since its cache was last flushed.
            dirty: bool = false,
            /// Its power or link went while dirty: some of it may be gone.
            /// The next flush says so.
            lost: bool = false,
            /// Its link was reset and it has not said who it is since: nothing
            /// else is sent before it does.
            unsure: bool = false,
            model_text: [40]u8 = @splat(0),
            model_len: u8 = 0,
            serial_text: [20]u8 = @splat(0),
            serial_len: u8 = 0,
            firmware_text: [8]u8 = @splat(0),
            firmware_len: u8 = 0,

            pub fn model(d: *const Drive) []const u8 {
                return d.model_text[0..d.model_len];
            }
            pub fn serial(d: *const Drive) []const u8 {
                return d.serial_text[0..d.serial_len];
            }
            pub fn firmware(d: *const Drive) []const u8 {
                return d.firmware_text[0..d.firmware_len];
            }

            fn ctx(p: *anyopaque) *Drive {
                return @ptrCast(@alignCast(p));
            }
            fn vread(p: *anyopaque, lba: u64, out: []u8) block.Error!void {
                const d = ctx(p);
                return d.owner.read(d, lba, out) catch |e| translate(e);
            }
            fn vwrite(p: *anyopaque, lba: u64, data: []const u8) block.Error!void {
                const d = ctx(p);
                return d.owner.write(d, lba, data) catch |e| translate(e);
            }
            fn vflush(p: *anyopaque) block.Error!void {
                const d = ctx(p);
                return d.owner.flush(d) catch |e| translate(e);
            }
        };

        io: *Io,
        mem: Memory,
        /// Bytes of BAR 5 that are mapped.
        window: u64,

        state: enum { new, running, down, dead } = .new,
        ports: u32 = 0,
        cap: u32 = 0,
        version: u32 = 0,
        deadline: u64 = std.math.maxInt(u64),
        drives: [MAX_PORTS]Drive = @splat(.{}),
        drive_count: usize = 0,

        /// What was seen and left alone.
        optical: u32 = 0,
        external: u32 = 0,
        refused: u32 = 0,
        hidden_nvme: u32 = 0,

        why: []const u8 = "",
        last_command: u8 = 0,
        last_is: u32 = 0,
        last_tfd: u32 = 0,
        last_serr: u32 = 0,
        resets: u32 = 0,
        retries: u32 = 0,

        const vtable = block.Disk.VTable{ .read = Drive.vread, .write = Drive.vwrite, .flush = Drive.vflush };

        /// Drive `i` as a disk; the controller must stay where it is.
        pub fn disk(self: *Self, i: usize) block.Disk {
            const d = &self.drives[i];
            return .{
                .ctx = d,
                .vtable = &vtable,
                .blocks = d.blocks,
                .block_bytes = @as(u32, 1) << d.shift,
                .max_bytes = d.max_bytes,
                .model = d.model(),
                .serial = d.serial(),
                .kind = if (d.rotating) "SATA disk" else "SATA SSD",
            };
        }

        fn translate(e: Error) block.Error {
            return switch (e) {
                error.Gone, error.Timeout, error.Changed => error.Timeout,
                error.Link, error.Refused, error.Unsupported => error.Device,
                error.BadRequest => error.Range,
            };
        }

        // ── Registers and waits ─────────────────────────────────────────

        fn at(port: u5, r: u32) u32 {
            return reg.PORTS + @as(u32, port) * 0x80 + r;
        }
        fn get(self: *Self, port: u5, r: u32) u32 {
            return self.io.read32(at(port, r));
        }
        fn put(self: *Self, port: u5, r: u32, v: u32) void {
            self.io.write32(at(port, r), v);
        }
        fn limit(self: *Self, us: u64) u64 {
            return @min(self.io.nowUs() +| us, self.deadline);
        }
        /// `register & mask` is `want` within `us`.
        fn wait(self: *Self, register: u32, mask: u32, want: u32, us: u64) Error!void {
            const until = self.limit(us);
            while (true) {
                const v = self.io.read32(register);
                if (v & mask == want) return;
                if (v == 0xffff_ffff and self.io.read32(reg.GHC) == 0xffff_ffff) return error.Gone;
                if (self.io.nowUs() > until) return error.Timeout;
                self.io.relax();
            }
        }

        // ── The controller ──────────────────────────────────────────────

        /// The controller taken over from the firmware, reset, and the
        /// drives on its ports identified; within about `us` altogether.
        /// Again after shutdown(): then they must be the same drives.
        pub fn start(self: *Self, us: u64) Error!void {
            if (self.state == .dead) return error.Timeout;
            self.deadline = self.io.nowUs() +| us;
            defer self.deadline = std.math.maxInt(u64);
            self.begin() catch |e| {
                self.state = .dead;
                self.io.stopDma();
                return e;
            };
            self.state = .running;
        }

        fn begin(self: *Self) Error!void {
            self.cap = self.io.read32(reg.CAP);
            self.version = self.io.read32(reg.VS);
            if (self.cap == 0xffff_ffff and self.version == 0xffff_ffff) return error.Gone;
            if (self.version == 0 or self.version >> 16 > 1) {
                self.why = "not an AHCI controller";
                return error.Unsupported;
            }
            std.debug.assert(self.mem.base % 4096 == 0 and self.mem.data_pages <= Memory.max_data_pages);
            const top = self.mem.base +% self.mem.bus + Memory.pages(self.mem.data_pages) * 4096;
            if (self.cap & CAP_S64A == 0 and top > 1 << 32) return error.BadRequest;
            if (self.drive_count != 0) self.noteLoss();
            try self.takeOver();
            try self.reset();
            self.countHidden();
            const again = self.drive_count != 0 or self.state == .down;
            if (!again) self.choosePorts();
            try self.wake();
            for (self.drives[0..self.drive_count]) |*d| {
                if (d.state == .dead) continue;
                self.meet(d) catch |e| {
                    if (e == error.Gone) return e;
                    self.leave(d);
                    d.state = if (again) .dead else .none;
                };
            }
            if (!again) {
                // (only those that answered stay, in the ports' order)
                var n: usize = 0;
                for (self.drives[0..self.drive_count]) |d| if (d.state == .running) {
                    self.drives[n] = d;
                    n += 1;
                };
                self.drive_count = n;
            }
        }

        /// Before a restart: the registers are not as this driver left them,
        /// or the link was away: what a cache held may be gone.
        fn noteLoss(self: *Self) void {
            const on = self.io.read32(reg.GHC) & GHC_AE != 0;
            for (self.drives[0..self.drive_count]) |*d| {
                if (!d.dirty) continue;
                const list: u32 = @truncate(self.area(d, LIST) +% self.mem.bus);
                if (!on or self.get(d.port, reg.CLB) != list or self.cameAnew(d)) d.lost = true;
            }
        }

        /// From the firmware's hands to ours (10.6.3).
        fn takeOver(self: *Self) Error!void {
            if (self.version < 0x0001_0200) return; // (no CAP2 before 1.2)
            if (self.io.read32(reg.CAP2) & 1 == 0) return;
            const v = self.io.read32(reg.BOHC);
            if (v & 1 == 0) return; // (it does not own it)
            self.io.write32(reg.BOHC, (v & ~@as(u32, 8)) | 2);
            const from = self.io.nowUs();
            var until = self.limit(25_000);
            while (true) {
                const now = self.io.read32(reg.BOHC);
                if (now == 0xffff_ffff) return error.Gone;
                if (now & 1 == 0) return;
                // (busy with its last commands: two seconds more)
                if (now & 0x10 != 0) until = @min(from + 2_000_000, self.deadline);
                // (a firmware that never lets go loses it all the same)
                if (self.io.nowUs() > until) return;
                self.io.relax();
            }
        }

        /// 10.4.3. The list of ports is the firmware's, and some controllers
        /// forget it.
        fn reset(self: *Self) Error!void {
            self.io.write32(reg.GHC, (self.io.read32(reg.GHC) & ~@as(u32, 3)) | GHC_AE);
            const ports = self.io.read32(reg.PI);
            // (all ones may be true of the ports, never of GHC)
            if (ports == 0xffff_ffff and self.io.read32(reg.GHC) == 0xffff_ffff) return error.Gone;
            self.io.write32(reg.GHC, GHC_AE | GHC_HR);
            try self.wait(reg.GHC, GHC_HR, 0, 1_000_000);
            self.io.write32(reg.GHC, GHC_AE);
            if (self.io.read32(reg.PI) != ports) self.io.write32(reg.PI, ports);
            self.ports = ports;
        }

        fn countHidden(self: *Self) void {
            self.hidden_nvme = 0;
            if (self.window < 0x1_0000 or self.io.read32(reg.REMAP_FLAG) & 1 == 0) return;
            const some = self.io.read32(reg.REMAP_CAP);
            if (some == 0xffff_ffff) return;
            for (0..3) |i| {
                if ((some >> @intCast(i)) & 1 != 0 and self.io.read32(reg.REMAP_CLASS + @as(u32, @intCast(i)) * 0x80) == 0x010802) self.hidden_nvme += 1;
            }
        }

        fn choosePorts(self: *Self) void {
            const last = self.cap & 0x1f;
            for (0..32) |p| {
                if ((self.ports >> @intCast(p)) & 1 == 0) continue;
                if (p > last and @popCount(self.ports) > last + 1) continue;
                if (at(@intCast(p), 0x80) > self.window) continue;
                self.drives[self.drive_count] = .{ .owner = self, .port = @intCast(p), .page = @intCast(self.drive_count) };
                self.drive_count += 1;
            }
        }

        // ── Ports ───────────────────────────────────────────────────────

        fn area(self: *Self, d: *const Drive, offset: u64) u64 {
            return self.mem.base + @as(u64, d.page) * 4096 + offset;
        }

        /// The command engine stopped (10.1.2, step 3).
        fn stopCommands(self: *Self, port: u5) Error!void {
            const v = self.get(port, reg.CMD);
            if (v & CMD_ST != 0) self.put(port, reg.CMD, v & ~(CMD_ST | CMD_ICC | CMD_CLO));
            try self.wait(at(port, reg.CMD), CMD_CR, 0, 500_000);
        }
        fn stopReceiving(self: *Self, port: u5) Error!void {
            const v = self.get(port, reg.CMD);
            if (v & CMD_FRE != 0) self.put(port, reg.CMD, v & ~(CMD_FRE | CMD_ICC | CMD_CLO));
            try self.wait(at(port, reg.CMD), CMD_FR, 0, 500_000);
        }

        /// Every port given its memory and its drive woken, all together;
        /// then a wait for their links.
        fn wake(self: *Self) Error!void {
            for (self.drives[0..self.drive_count]) |*d| {
                if (d.state == .dead) continue;
                try self.stopCommands(d.port);
                try self.stopReceiving(d.port);
                @memset(@as([*]u8, @ptrFromInt(self.area(d, 0)))[0..4096], 0);
                const base = self.area(d, 0) +% self.mem.bus;
                self.put(d.port, reg.CLB, @truncate(base + LIST));
                self.put(d.port, reg.FB, @truncate(base + FIS));
                if (self.cap & CAP_S64A != 0) {
                    self.put(d.port, reg.CLBU, @truncate(base >> 32));
                    self.put(d.port, reg.FBU, @truncate(base >> 32));
                }
                self.put(d.port, reg.IE, 0);
                self.clearErrors(d.port);
                self.io.barrier();
                self.put(d.port, reg.SCTL, SCTL_AWAKE);
                const v = self.get(d.port, reg.CMD) & ~(CMD_ICC | CMD_CLO | CMD_LINK_SAVING);
                self.put(d.port, reg.CMD, v | CMD_FRE | CMD_SUD | CMD_POD | CMD_ACTIVE);
            }
            // An empty port says nothing: half a second for the first sign,
            // longer for a drive that is coming.
            const from = self.io.nowUs();
            const until = self.limit(5_000_000);
            while (true) {
                var up = true;
                var coming = false;
                for (self.drives[0..self.drive_count]) |*d| {
                    if (d.state == .dead) continue;
                    const link = self.get(d.port, reg.SSTS) & 0xf;
                    if (link != 3) up = false;
                    if (link == 1) coming = true;
                }
                const now = self.io.nowUs();
                if (up or now > until or (!coming and now - from > 500_000)) return;
                self.io.relax();
            }
        }

        fn clearErrors(self: *Self, port: u5) void {
            self.put(port, reg.SERR, 0xffff_ffff);
            self.put(port, reg.IS, 0xffff_ffff);
        }

        fn run(self: *Self, port: u5) void {
            const v = self.get(port, reg.CMD) & ~(CMD_ICC | CMD_CLO);
            self.put(port, reg.CMD, v | CMD_FRE | CMD_ST);
        }

        /// What is on a port: identified, or an error for a port that is
        /// empty or has something else.
        fn meet(self: *Self, d: *Drive) Error!void {
            const link = self.get(d.port, reg.SSTS);
            if (link & 0xf != 3) return error.Link;
            if (self.get(d.port, reg.CMD) & CMD_ESP != 0) {
                self.external += 1;
                return error.Unsupported;
            }
            // (the first FIS is only taken in once DIAG.X is clear: 10.1.2)
            self.clearErrors(d.port);
            self.wait(at(d.port, reg.TFD), TFD_BUSY, 0, SPIN_US) catch |e| {
                if (e != error.Timeout) return e;
                self.note(d.port);
                return self.refuse("a drive that does not get ready");
            };
            switch (self.get(d.port, reg.SIG)) {
                SIG_ATA => {},
                SIG_ATAPI => {
                    self.optical += 1;
                    return error.Unsupported;
                },
                else => return self.refuse("neither a disk nor an optical drive"),
            }
            self.run(d.port);
            const was = d.*;
            d.state = .running;
            errdefer d.state = was.state;
            try self.command(d, IDENTIFY, ADMIN_US);
            const found = parse(self.answer(d)) catch |e| return self.refuse(switch (e) {
                error.NotADisk => "not a fixed disk",
                error.Old => "a drive without DMA",
                error.Locked => "locked with a password",
                error.BlockSize => "a block size that is not 512 or 4096",
                error.Empty => "a drive without blocks",
            });
            if (was.known and !same(d, &found)) {
                self.why = ANOTHER;
                return error.Changed;
            }
            d.hot_plug = self.get(d.port, reg.CMD) & CMD_HPCP != 0;
            d.blocks = found.blocks;
            d.shift = found.shift;
            d.long = found.long;
            d.cached = found.cached;
            d.rotating = found.rotating;
            d.model_text = found.model_text;
            d.model_len = found.model_len;
            d.serial_text = found.serial_text;
            d.serial_len = found.serial_len;
            d.firmware_text = found.firmware_text;
            d.firmware_len = found.firmware_len;
            // (a 28-bit command carries 256 blocks at most)
            const own = self.mem.data_pages * 4096;
            d.max_bytes = if (d.long) own else @min(own, @as(u32, 256) << d.shift);
            d.known = true;
            d.unsure = false;
            // Its fastest transfer mode, for bridges that care; a drive that
            // does not is asked in vain.
            if (found.mode) |mode| self.command(d, .{ .code = ata.set_features, .feature = 3, .count = mode }, ADMIN_US) catch |e| if (e != error.Refused) return e;
        }

        fn refuse(self: *Self, why: []const u8) Error {
            self.why = why;
            self.refused += 1;
            return error.Unsupported;
        }

        /// A port that is not used (any more): its engines off.
        fn leave(self: *Self, d: *Drive) void {
            const was = self.deadline;
            self.deadline = self.io.nowUs() +| 1_500_000;
            defer self.deadline = was;
            self.stopCommands(d.port) catch return self.io.stopDma();
            self.stopReceiving(d.port) catch return self.io.stopDma();
        }

        // ── Commands ────────────────────────────────────────────────────

        const Command = struct {
            code: u8,
            feature: u8 = 0,
            count: u16 = 0,
            lba: u48 = 0,
            device: u8 = 0,
            /// Bytes to or from the data buffer.
            len: u32 = 0,
            write: bool = false,
            /// Answers go to the port's own page.
            own: bool = false,
        };
        const IDENTIFY = Command{ .code = ata.identify, .len = 512, .own = true };
        const ANOTHER = "another drive in its place";

        fn answer(self: *Self, d: *const Drive) *const [512]u8 {
            return @ptrFromInt(self.area(d, ANSWER));
        }
        fn same(d: *const Drive, found: *const Found) bool {
            return found.blocks == d.blocks and found.shift == d.shift and std.mem.eql(u8, found.model(), d.model()) and std.mem.eql(u8, found.serial(), d.serial());
        }

        fn buffer(self: *Self) []u8 {
            return @as([*]u8, @ptrFromInt(self.mem.base + Memory.fixed_pages * 4096))[0 .. self.mem.data_pages * 4096];
        }

        fn note(self: *Self, port: u5) void {
            self.last_is = self.get(port, reg.IS);
            self.last_tfd = self.get(port, reg.TFD);
            self.last_serr = self.get(port, reg.SERR);
        }

        /// One command in slot 0 (5.5.1).
        fn once(self: *Self, d: *Drive, c: Command, us: u64) Error!void {
            self.last_command = c.code;
            const table: [*]volatile u32 = @ptrFromInt(self.area(d, TABLE));
            const fis = [5]u32{
                0x27 | (1 << 15) | (@as(u32, c.code) << 16) | (@as(u32, c.feature) << 24),
                @as(u32, @as(u24, @truncate(c.lba))) | (@as(u32, c.device) << 24),
                @as(u24, @truncate(c.lba >> 24)),
                c.count,
                0,
            };
            for (fis, 0..) |v, i| table[i] = v;
            const from = (if (c.own) self.area(d, ANSWER) else self.mem.base + Memory.fixed_pages * 4096) +% self.mem.bus;
            table[32] = @truncate(from);
            table[33] = @truncate(from >> 32);
            table[34] = 0;
            table[35] = c.len -| 1;
            const header: [*]volatile u32 = @ptrFromInt(self.area(d, LIST));
            const where = self.area(d, TABLE) +% self.mem.bus;
            header[0] = 5 | (@as(u32, @intFromBool(c.write)) << 6) | (@as(u32, @intFromBool(c.len != 0)) << 16);
            header[1] = 0;
            header[2] = @truncate(where);
            header[3] = @truncate(where >> 32);
            self.put(d.port, reg.IS, 0xffff_ffff);
            self.io.barrier();
            self.put(d.port, reg.CI, 1);

            const until = self.limit(us);
            while (true) {
                const is = self.get(d.port, reg.IS);
                const issued = self.get(d.port, reg.CI);
                if (is == 0xffff_ffff and issued == 0xffff_ffff) return error.Gone;
                if (is & (IS_TFES | IS_BROKEN | IS_LINK) != 0) {
                    self.note(d.port);
                    return if (is & (IS_BROKEN | IS_LINK) != 0) error.Link else error.Refused;
                }
                if (issued & 1 == 0) {
                    self.io.barrier();
                    if (self.get(d.port, reg.TFD) & TFD_ERR != 0) {
                        self.note(d.port);
                        return error.Refused;
                    }
                    // (less than asked for is not what was asked for)
                    if (c.len != 0 and !c.write and header[1] != c.len) {
                        self.note(d.port);
                        return error.Link;
                    }
                    return;
                }
                if (self.io.nowUs() > until) {
                    self.note(d.port);
                    return error.Timeout;
                }
                self.io.relax();
            }
        }

        /// The link was away since the last look, or is now.
        fn cameAnew(self: *Self, d: *const Drive) bool {
            return self.get(d.port, reg.SERR) & SERR_CAME != 0 or self.get(d.port, reg.SSTS) & 0xf != 3;
        }

        /// The port ready for its next command after an error (6.2.2.1).
        /// True: its link was reset or had been away, so that it may be
        /// another drive now.
        fn recover(self: *Self, d: *Drive, timeout: bool) Error!bool {
            const came = self.cameAnew(d);
            if (came and d.dirty) d.lost = true;
            const hard = timeout or came;
            var fresh = false;
            self.resets += 1;
            const stopped = if (self.stopCommands(d.port)) true else |e| if (e == error.Gone) return e else false;
            self.clearErrors(d.port);
            if (hard or !stopped or self.get(d.port, reg.TFD) & TFD_BUSY != 0) {
                // COMRESET (10.4.2)
                fresh = true;
                d.unsure = true;
                self.put(d.port, reg.SCTL, SCTL_AWAKE | 1);
                self.io.delay(2_000);
                self.put(d.port, reg.SCTL, SCTL_AWAKE);
                try self.wait(at(d.port, reg.SSTS), 0xf, 3, 5_000_000);
                self.clearErrors(d.port);
                try self.wait(at(d.port, reg.CMD), CMD_CR, 0, 500_000);
                try self.wait(at(d.port, reg.TFD), TFD_BUSY, 0, 15_000_000);
            }
            self.run(d.port);
            return fresh;
        }

        /// The drive on the port asked who it is, until an answer comes from
        /// a link that stayed up: nothing else is sent before that.
        fn ask(self: *Self, d: *Drive) Error!void {
            var tries: u32 = 0;
            while (true) : (tries += 1) {
                var failed: Error = error.Link;
                if (self.once(d, IDENTIFY, ADMIN_US)) {
                    if (!self.cameAnew(d)) break;
                } else |e| failed = e;
                if (failed == error.Gone or failed == error.Timeout) return failed;
                // (ready for the next command, even when this gives up)
                _ = try self.recover(d, false);
                if (tries == 3) return failed;
            }
            const found = parse(self.answer(d)) catch {
                self.why = ANOTHER;
                return error.Changed;
            };
            if (same(d, &found)) {
                d.unsure = false;
                return;
            }
            self.why = ANOTHER;
            return error.Changed;
        }

        /// ask(), and a drive that is another one or does not answer is not
        /// used again. (After link errors only, it is asked again next time.)
        fn confirm(self: *Self, d: *Drive) Error!void {
            self.ask(d) catch |e| {
                if (e == error.Gone) {
                    self.state = .dead;
                    self.io.stopDma();
                    return e;
                }
                if (e == error.Link) return e;
                self.giveUp(d);
                return if (e == error.Changed) e else error.Timeout;
            };
        }

        /// The drive itself asked again whether it is still the one that was
        /// found. If not it is not used again.
        pub fn reidentify(self: *Self, d: *Drive) Error!void {
            try self.ready(d);
            try self.confirm(d);
        }

        /// A command with what can be done when it fails: again after a link
        /// error (three times), once after any other or no answer. A port
        /// that does not recover is given up on.
        fn command(self: *Self, d: *Drive, c: Command, us: u64) Error!void {
            var tries: u32 = 0;
            while (true) {
                const e = if (self.once(d, c, us)) return else |e| e;
                if (e == error.Gone) {
                    self.state = .dead;
                    self.io.stopDma();
                    return e;
                }
                const fresh = self.recover(d, e == error.Timeout or self.last_is & IS_CAME != 0) catch |worse| {
                    self.giveUp(d);
                    return if (worse == error.Gone) worse else error.Timeout;
                };
                // (meet() compares what a first IDENTIFY says)
                if (fresh and d.known and c.code != ata.identify) try self.confirm(d);
                tries += 1;
                // (aborted: the drive does not know the command)
                const known = e != error.Refused or (self.last_tfd >> 8) & 0x04 == 0 or (self.last_tfd >> 8) & 0x80 != 0;
                if (!known or tries > @as(u32, if (e == error.Link) 3 else 1)) {
                    if (e == error.Timeout) self.giveUp(d);
                    return e;
                }
                self.retries += 1;
            }
        }

        fn giveUp(self: *Self, d: *Drive) void {
            d.state = .dead;
            self.leave(d);
        }

        // ── Reading and writing ─────────────────────────────────────────

        /// The controller awake and this drive running (started again after
        /// a shutdown for sleep, or when it lost its state with its power).
        fn ready(self: *Self, d: *Drive) Error!void {
            switch (self.state) {
                .dead => return error.Timeout,
                .new => return error.BadRequest,
                .down => try self.start(RESTART_US),
                .running => if (d.state == .running) {
                    if (self.io.read32(reg.GHC) == 0xffff_ffff) {
                        self.state = .dead;
                        self.io.stopDma();
                        return error.Gone;
                    }
                    if (!self.awake(d)) {
                        try self.start(RESTART_US);
                    } else if (self.cameAnew(d) or d.unsure) {
                        // Out and in again while nobody asked: maybe another.
                        if (self.cameAnew(d)) _ = self.recover(d, false) catch |e| {
                            self.giveUp(d);
                            return if (e == error.Gone) e else error.Timeout;
                        };
                        try self.confirm(d);
                    }
                },
            }
            if (d.state != .running) return error.Timeout;
        }

        /// Its registers are as this driver left them (the ports only answer
        /// in AHCI mode).
        fn awake(self: *Self, d: *Drive) bool {
            return self.io.read32(reg.GHC) & GHC_AE != 0 and self.get(d.port, reg.CMD) & CMD_ST != 0;
        }

        fn transfer(self: *Self, d: *Drive, lba: u64, len: usize, write_it: bool) Error!void {
            const n = len >> d.shift;
            const c: Command = if (d.long) .{
                .code = if (write_it) ata.write_dma_ext else ata.read_dma_ext,
                .count = @truncate(n), // (0 is 65536)
                .lba = @intCast(lba),
                .device = 0x40,
                .len = @intCast(len),
                .write = write_it,
            } else .{
                .code = if (write_it) ata.write_dma else ata.read_dma,
                .count = @as(u8, @truncate(n)), // (0 is 256)
                .lba = @as(u24, @truncate(lba)),
                .device = 0x40 | @as(u8, @intCast(lba >> 24)),
                .len = @intCast(len),
                .write = write_it,
            };
            return self.command(d, c, IO_US);
        }

        fn check(d: *const Drive, lba: u64, len: usize) Error!void {
            const unit = @as(usize, 1) << d.shift;
            if (len == 0 or len > d.max_bytes or len % unit != 0) return error.BadRequest;
            if (lba >= d.blocks or len >> d.shift > d.blocks - lba) return error.BadRequest;
        }

        pub fn read(self: *Self, d: *Drive, lba: u64, out: []u8) Error!void {
            try check(d, lba, out.len);
            try self.ready(d);
            try self.transfer(d, lba, out.len, false);
            @memcpy(out, self.buffer()[0..out.len]);
        }

        pub fn write(self: *Self, d: *Drive, lba: u64, from: []const u8) Error!void {
            try check(d, lba, from.len);
            try self.ready(d);
            @memcpy(self.buffer()[0..from.len], from);
            if (d.cached) d.dirty = true;
            try self.transfer(d, lba, from.len, true);
        }

        /// What was written is on the medium. (With its cache off it was
        /// when each write ended.) An error, once, when the drive lost its
        /// power or its link since: some of it may be gone.
        pub fn flush(self: *Self, d: *Drive) Error!void {
            if (d.state != .running or self.state == .dead) return error.Timeout;
            // (a shutdown that went well flushed it: not dirty)
            if (d.dirty) {
                try self.ready(d);
                try self.command(d, .{ .code = if (d.long) ata.flush_ext else ata.flush, .device = 0x40 }, FLUSH_US);
                d.dirty = false;
            }
            if (d.lost) {
                d.lost = false;
                self.why = "it lost its power or link before a flush";
                return error.Link;
            }
        }

        // ── Shutdown ────────────────────────────────────────────────────

        /// Every drive's cache written out, and with `power_goes` the drives
        /// parked, within about `us`; then their ports stopped. True: all of
        /// them answered (or it was never started). They start again when
        /// used.
        pub fn shutdown(self: *Self, us: u64, power_goes: bool) bool {
            switch (self.state) {
                .new => return true,
                .down => {
                    for (self.drives[0..self.drive_count]) |*d| if (d.dirty) return false;
                    return true;
                },
                .dead => return false,
                .running => {},
            }
            self.deadline = self.io.nowUs() +| us;
            defer self.deadline = std.math.maxInt(u64);
            var good = true;
            for (self.drives[0..self.drive_count]) |*d| {
                if (d.state != .running) {
                    if (d.dirty) good = false;
                    continue;
                }
                var fine = true;
                // (its power went already: nothing to say to it)
                if (!self.awake(d)) {
                    if (d.dirty) good = false;
                    continue;
                }
                const came = self.cameAnew(d);
                if (came or d.unsure) {
                    // (not asked anything: it may be another drive)
                    if (d.dirty) {
                        if (came) d.lost = true;
                        good = false;
                    }
                } else {
                    if (d.cached) {
                        if (self.once(d, .{ .code = if (d.long) ata.flush_ext else ata.flush, .device = 0x40 }, FLUSH_US)) {
                            d.dirty = false;
                        } else |_| fine = false;
                    }
                    if (power_goes and fine) self.once(d, .{ .code = ata.standby_immediate, .device = 0x40 }, ADMIN_US) catch {
                        fine = false;
                    };
                    if (!fine) good = false;
                }
                self.stopCommands(d.port) catch {
                    good = false;
                    continue;
                };
                self.stopReceiving(d.port) catch {
                    good = false;
                };
            }
            self.state = .down;
            return good;
        }
    };
}

// ── IDENTIFY DEVICE ─────────────────────────────────────────────────────────

const Found = struct {
    blocks: u64 = 0,
    shift: u5 = 9,
    long: bool = false,
    cached: bool = false,
    rotating: bool = false,
    mode: ?u16 = null,
    model_text: [40]u8 = @splat(0),
    model_len: u8 = 0,
    serial_text: [20]u8 = @splat(0),
    serial_len: u8 = 0,
    firmware_text: [8]u8 = @splat(0),
    firmware_len: u8 = 0,

    fn model(f: *const Found) []const u8 {
        return f.model_text[0..f.model_len];
    }
    fn serial(f: *const Found) []const u8 {
        return f.serial_text[0..f.serial_len];
    }
};

/// The drive's 256 words (ACS, "IDENTIFY DEVICE data").
pub fn parse(page: *const [512]u8) error{ NotADisk, Old, Locked, BlockSize, Empty }!Found {
    var w: [256]u16 = undefined;
    for (&w, 0..) |*x, i| x.* = std.mem.readInt(u16, page[i * 2 ..][0..2], .little);
    // Bit 15: not ATA; bit 7: a removable medium.
    if (w[0] & 0x8080 != 0) return error.NotADisk;
    if (w[49] & 0x0300 != 0x0300) return error.Old; // LBA and DMA
    // Words 82 to 87 count when word 83 says so (bits 15:14 are 01).
    const said = w[83] >> 14 == 1;
    if (w[128] & 4 != 0) return error.Locked;
    var f = Found{};
    f.long = said and w[83] & 0x0400 != 0;
    f.cached = !said or w[85] & 0x20 != 0;
    f.blocks = if (f.long)
        (@as(u64, w[103]) << 48) | (@as(u64, w[102]) << 32) | (@as(u64, w[101]) << 16) | w[100]
    else
        (@as(u64, w[61] & 0x0fff) << 16) | w[60];
    if (f.blocks == 0) return error.Empty;
    // Word 106 (when bits 15:14 are 01), bit 12: blocks of words 117 and 118.
    if (w[106] >> 14 == 1 and w[106] & 0x1000 != 0) {
        const words = (@as(u32, w[118]) << 16) | w[117];
        f.shift = switch (words) {
            256 => 9,
            2048 => 12,
            else => return error.BlockSize,
        };
    }
    if (f.long and f.blocks > 1 << 48) return error.BlockSize;
    f.rotating = w[217] != 1;
    if (w[53] & 4 != 0 and w[88] & 0x7f != 0) f.mode = 0x40 | @as(u16, 6 - @clz(@as(u7, @truncate(w[88]))));
    f.serial_len = text(&f.serial_text, page[20..40]);
    f.firmware_len = text(&f.firmware_text, page[46..54]);
    f.model_len = text(&f.model_text, page[54..94]);
    return f;
}

/// An ATA string: two characters a word, the first in the high byte.
fn text(out: []u8, field: []const u8) u8 {
    var b: [40]u8 = undefined;
    for (field, 0..) |c, i| b[i ^ 1] = c;
    const s = std.mem.trim(u8, b[0..field.len], " \x00");
    for (out[0..s.len], s) |*o, c| o.* = if (c >= 0x20 and c < 0x7f) c else '?';
    return @intCast(s.len);
}

test {
    _ = @import("ahci_test.sig");
}
