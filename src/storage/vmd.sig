//! Intel's Volume Management Device: a PCI function that hides the laptop's
//! NVMe drive (and sometimes its SATA controller) from the ordinary PCI scan
//! when the firmware's "VMD" setting is on, which is how many Tiger Lake and
//! later laptops ship. Behind it is a PCI domain of its own: its
//! configuration space is in the function's BAR 0 (CFGBAR), and the devices
//! there answer in the memory window of BAR 2 (MEMBAR1). Nobody has numbered
//! its buses or placed its BARs, so this does: from scratch, the same way
//! each time.
//!
//! Interrupts from there would come through the VMD's own MSI-X; a driver
//! that polls needs none, and a device's DMA passes through untouched.
//!
//! Device numbers, registers and rules are facts from Linux's
//! drivers/pci/controller/vmd.c and FreeBSD's sys/dev/vmd/vmd.c
//! (BSD-2-Clause); bridges are the PCI-to-PCI Bridge specification's.
//!
//! Configuration cycles must not overlap (some of these processors deadlock
//! otherwise): one caller at a time.
const std = @import("std");
const attach = @import("attach.sig");

pub const VENDOR: u16 = 0x8086;
/// Tiger Lake, Rocket Lake, Alder Lake, Raptor Lake, Meteor Lake, Arrow
/// Lake, Panther Lake, Wildcat Lake, Nova Lake; Skylake and Ice Lake
/// servers. (28c1 keeps its bus numbers in a way of its own: not done.)
pub const DEVICES = [_]u16{ 0x9a0b, 0x4c3d, 0x467f, 0xa77f, 0x7d0b, 0xad0b, 0xb60b, 0xb06f, 0xb07f, 0xd70b, 0xd73b, 0x201d, 0x28c0 };

pub fn isVmd(vendor: u16, device: u16) bool {
    return vendor == VENDOR and std.mem.indexOfScalar(u16, &DEVICES, device) != null;
}

pub const Error = error{
    /// The function is not on the bus.
    Gone,
    /// `why` says what.
    Unsupported,
};

/// The VMD function's own configuration registers.
const VMCAP = 0x40;
const VMCONFIG = 0x44;
const BUSRANGE0 = 0xc8;
const BUSRANGE1 = 0xcc;
const MEMBAR1_SPLIT = 0xd0;

const CLASS_NVME: u32 = 0x010802;
const CLASS_AHCI: u32 = 0x010601;
const CLASS_BRIDGE: u32 = 0x0604;

pub const Kind = enum { nvme, ahci };
pub const Found = struct {
    kind: Kind,
    vendor: u16,
    device: u16,
    bus: u8,
    dev: u5,
    func: u3,
    /// Its configuration space in CFGBAR.
    config: u32,
    /// Its register BAR (0 for NVMe, 5 for AHCI): a processor's address.
    base: u64,
    size: u64,
    /// What the bridges above it say of unplugging it.
    above: attach.Evidence = .{},
};

pub const MAX_FOUND = 8;
const MAX_DEPTH = 4;

/// `Io`: own32(offset) reads the VMD function's configuration space;
/// read32/write32/write16(offset) reach CFGBAR; nowUs(); delay(us); relax().
pub fn Domain(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: *Io,
        /// BAR 0's size, and BAR 2's address and size.
        config_bytes: u64,
        window: u64,
        window_bytes: u64,

        first: u8 = 0,
        last: u8 = 0,
        deadline: u64 = 0,
        /// The next free bus number and address, and their ends.
        next_bus: u16 = 0,
        bus_end: u16 = 0,
        next_at: u64 = 0,
        end_at: u64 = 0,

        found: [MAX_FOUND]Found = undefined,
        count: usize = 0,
        /// What was there, for the log.
        functions: u32 = 0,
        bridges: u32 = 0,
        unplaced: u32 = 0,
        why: []const u8 = "",

        fn refuse(self: *Self, why: []const u8) Error {
            self.why = why;
            return error.Unsupported;
        }

        const Config = struct {
            io: *Io,
            f: u32,
            pub fn read32(c: *const @This(), at: u32) u32 {
                return c.io.read32(c.f + at);
            }
        };

        // ── Configuration space behind it ───────────────────────────────

        fn where(self: *Self, bus: u16, dev: u5, func: u3) u32 {
            return (@as(u32, bus - self.first) << 20) | (@as(u32, dev) << 15) | (@as(u32, func) << 12);
        }
        /// (its configuration writes are posted: a read brings them home)
        fn put32(self: *Self, at: u32, v: u32) void {
            self.io.write32(at, v);
            _ = self.io.read32(at);
        }
        fn put16(self: *Self, at: u32, v: u16) void {
            self.io.write16(at, v);
            _ = self.io.read32(at & ~@as(u32, 3));
        }

        fn capability(self: *Self, f: u32, id: u8) u32 {
            if (self.io.read32(f + 4) & 0x0010_0000 == 0) return 0;
            var at = self.io.read32(f + 0x34) & 0xfc;
            for (0..48) |_| {
                if (at < 0x40) return 0;
                const head = self.io.read32(f + at);
                if (head & 0xff == id) return at;
                at = (head >> 8) & 0xfc;
            }
            return 0;
        }

        /// Fully on. True: it was not.
        fn powerOn(self: *Self, f: u32) bool {
            const at = self.capability(f, 1);
            if (at == 0) return false;
            const v = self.io.read32(f + at + 4);
            if (v & 3 == 0) return false;
            // (without its PME status, which a 1 clears)
            self.put16(f + at + 4, @truncate(v & 0x7ffc));
            return true;
        }

        // ── The scan ────────────────────────────────────────────────────

        /// Buses numbered, windows and BARs placed, and the drives'
        /// controllers in `found`. Their memory decoding and bus mastering
        /// are on afterwards. Takes about `us` at most.
        pub fn scan(self: *Self, us: u64) Error!void {
            self.deadline = self.io.nowUs() +| us;
            self.count = 0;
            self.functions = 0;
            self.bridges = 0;
            self.unplaced = 0;
            if (self.io.own32(0) == 0xffff_ffff) return error.Gone;
            if (self.config_bytes < 1 << 20) return self.refuse("no configuration window");
            if (self.window == 0 or self.window_bytes < 1 << 20) return self.refuse("no memory window");
            // (a bridge passes on memory that is not prefetchable below 4 GiB
            // only)
            if (self.window + self.window_bytes > 1 << 32) return self.refuse("a memory window above 4 GiB");
            const buses: u16 = @intCast(@min(self.config_bytes >> 20, 256));
            var setting: u32 = 0;
            if (self.io.own32(VMCAP) & 1 != 0) setting = (self.io.own32(VMCONFIG) >> 8) & 3;
            self.first = switch (setting) {
                0 => 0,
                1 => 0x80,
                else => 0xe0,
            };
            self.last = @intCast(@min(@as(u16, self.first) + buses - 1, 0xff));
            if (setting != 3) return self.root(self.first, self.last, self.window, self.window + self.window_bytes);
            // Two root buses share it (since Arrow Lake).
            const split = self.io.own32(MEMBAR1_SPLIT);
            if (split == 0 or split >= self.window_bytes) return self.refuse("its memory is split in a way that makes no sense");
            for ([_]u32{ BUSRANGE0, BUSRANGE1 }, 0..) |r, i| {
                const v = self.io.own32(r);
                const from: u8 = @truncate(v);
                const to: u8 = @truncate(v >> 8);
                if (from > to or from < self.first or to > self.last) return self.refuse("its buses are split in a way that makes no sense");
                const start = self.window + if (i == 0) 0 else split;
                const end = if (i == 0) self.window + split else self.window + self.window_bytes;
                try self.root(from, to, start, end);
            }
        }

        fn root(self: *Self, bus: u8, last: u8, from: u64, to: u64) Error!void {
            self.next_bus = @as(u16, bus) + 1;
            self.bus_end = last;
            self.next_at = from;
            self.end_at = to & ~@as(u64, 0xf_ffff); // (a bridge's window is whole MiB)
            // Bridges asleep: their links need a moment after waking.
            var woken = false;
            for (0..32) |d| {
                var functions: u8 = 1;
                var n: u8 = 0;
                while (n < functions) : (n += 1) {
                    const f = self.where(bus, @intCast(d), @intCast(n));
                    if (!present(self.io.read32(f))) continue;
                    if (n == 0 and (self.io.read32(f + 0xc) >> 23) & 1 != 0) functions = 8;
                    if (self.powerOn(f)) woken = true;
                }
            }
            if (woken) self.io.delay(100_000);
            self.visit(bus, 0, .{});
        }

        fn present(id: u32) bool {
            // (FFFF0001h: a device that is not ready to answer yet)
            return id != 0xffff_ffff and id != 0 and id & 0xffff != 1;
        }

        /// The firmware's bus numbers and windows taken from every bridge on
        /// a bus: one that kept them would answer for a bus given to another.
        fn quiet(self: *Self, bus: u16) void {
            for (0..32) |d| {
                var functions: u8 = 1;
                var n: u8 = 0;
                while (n < functions) : (n += 1) {
                    const f = self.where(bus, @intCast(d), @intCast(n));
                    if (!present(self.io.read32(f))) continue;
                    const header = self.io.read32(f + 0xc) >> 16;
                    if (n == 0 and header & 0x80 != 0) functions = 8;
                    if (header & 0x7f != 1) continue;
                    self.command(f, (@as(u16, @truncate(self.io.read32(f + 4))) & 0x0440) | 0x0400);
                    // I/O and prefetchable windows shut, the memory one for
                    // now (base above limit).
                    self.put32(f + 0x30, 0x0000_ffff);
                    self.put16(f + 0x1c, 0x00f0);
                    self.put32(f + 0x30, 0);
                    self.put32(f + 0x20, 0x0000_fff0);
                    self.put32(f + 0x2c, 0);
                    self.put32(f + 0x24, 0x0000_fff0);
                    self.put32(f + 0x28, 0xffff_ffff);
                    self.put32(f + 0x18, self.io.read32(f + 0x18) & 0xff00_0000);
                }
            }
        }

        fn visit(self: *Self, bus: u16, depth: u32, above: attach.Evidence) void {
            self.quiet(bus);
            for (0..32) |d| {
                var functions: u8 = 1;
                var n: u8 = 0;
                while (n < functions) : (n += 1) {
                    const f = self.where(bus, @intCast(d), @intCast(n));
                    const id = self.io.read32(f);
                    if (!present(id)) continue;
                    const header = self.io.read32(f + 0xc) >> 16;
                    if (n == 0 and header & 0x80 != 0) functions = 8;
                    self.functions += 1;
                    const class = self.io.read32(f + 8) >> 8;
                    if (header & 0x7f == 1 and class >> 8 == CLASS_BRIDGE) {
                        self.bridges += 1;
                        self.bridge(f, bus, depth, above);
                    } else if (header & 0x7f == 0) {
                        self.endpoint(f, bus, @intCast(d), @intCast(n), id, class, above);
                    }
                }
            }
        }

        fn command(self: *Self, f: u32, v: u16) void {
            // (the status half above it is write-1-to-clear)
            self.put16(f + 4, v);
        }

        /// A bridge: its buses, and once what is behind it is placed, its
        /// window.
        fn bridge(self: *Self, f: u32, bus: u16, depth: u32, above: attach.Evidence) void {
            if (depth + 1 >= MAX_DEPTH or self.next_bus > self.bus_end) return;
            const secondary = self.next_bus;
            self.next_bus += 1;
            const timer = self.io.read32(f + 0x18) & 0xff00_0000;
            self.put32(f + 0x18, timer | (@as(u32, self.bus_end) << 16) | (@as(u32, secondary) << 8) | bus);
            const from = std.mem.alignForward(u64, self.next_at, 1 << 20);
            if (self.answers(f, secondary)) {
                self.next_at = from;
                self.visit(secondary, depth + 1, above.below(attach.bridge(&Config{ .io = self.io, .f = f })));
            }
            self.put32(f + 0x18, timer | (@as(u32, self.next_bus - 1) << 16) | (@as(u32, secondary) << 8) | bus);
            if (self.next_at <= from) return;
            const to = std.mem.alignForward(u64, self.next_at, 1 << 20);
            self.next_at = to;
            self.put32(f + 0x20, (@as(u32, @intCast((to - 1) >> 20)) << 20) | (@as(u32, @intCast(from >> 20)) << 4));
            self.command(f, (@as(u16, @truncate(self.io.read32(f + 4))) & 0x0440) | 0x0406);
        }

        /// Whether a device is on the bus just numbered; one that the port
        /// sees may take a while to answer.
        fn answers(self: *Self, f: u32, bus: u16) bool {
            const at = self.where(bus, 0, 0);
            if (present(self.io.read32(at))) return true;
            const express = self.capability(f, 0x10);
            if (express == 0) return true;
            // Only a slot's port (root 4, a switch's downstream 6) has its
            // one device at 0; a switch's inside starts where it likes.
            const port = (self.io.read32(f + express) >> 20) & 0xf;
            if (port != 4 and port != 6) return true;
            // Link Status: the data link layer is up; Slot Status: presence.
            if ((self.io.read32(f + express + 0x10) >> 29) & 1 == 0 and (self.io.read32(f + express + 0x18) >> 22) & 1 == 0) return false;
            const until = @min(self.io.nowUs() +| 1_000_000, self.deadline);
            while (self.io.nowUs() < until) {
                self.io.delay(10_000);
                if (present(self.io.read32(at))) return true;
            }
            return false;
        }

        fn endpoint(self: *Self, f: u32, bus: u16, d: u5, n: u3, id: u32, class: u32, above: attach.Evidence) void {
            const kind: Kind = switch (class) {
                CLASS_NVME => .nvme,
                CLASS_AHCI => .ahci,
                else => return,
            };
            if (self.count == MAX_FOUND) return;
            if (self.powerOn(f)) self.io.delay(10_000);
            self.command(f, 0x0400); // silent while its BARs move
            const wanted: u32 = if (kind == .nvme) 0 else 5;
            var base: u64 = 0;
            var size: u64 = 0;
            // The one that matters first: the room is not endless.
            for ([_]bool{ true, false }) |main| {
                var i: u32 = 0;
                while (i < 6) : (i += 1) {
                    const at = f + 0x10 + i * 4;
                    const was = self.io.read32(at);
                    const wide = was & 7 == 4;
                    defer if (wide) {
                        i += 1;
                    };
                    if (was & 1 != 0 or main != (i == wanted)) continue;
                    if (wide and i == 5) continue;
                    // (all ones written, and what stays 0 is its size)
                    self.put32(at, 0xffff_ffff);
                    const low = self.io.read32(at) & 0xffff_fff0;
                    if (wide) self.put32(at + 4, 0);
                    if (low == 0) {
                        self.put32(at, 0);
                        continue;
                    }
                    const bytes = @as(u64, ~low) + 1;
                    const to = std.mem.alignForward(u64, self.next_at, bytes);
                    if (to + bytes > self.end_at) {
                        self.put32(at, 0);
                        // (an extra BAR without room: left at 0, where no
                        // bridge sends anything)
                        if (main) break;
                        continue;
                    }
                    self.next_at = to + bytes;
                    self.put32(at, @intCast(to));
                    if (main) {
                        base = to;
                        size = bytes;
                    }
                }
            }
            if (base == 0 or @as(u64, self.io.read32(f + 0x10 + wanted * 4) & 0xffff_fff0) != base) {
                self.unplaced += 1;
                self.why = "no room for a drive's registers";
                return;
            }
            self.command(f, 0x0406);
            self.found[self.count] = .{
                .kind = kind,
                .vendor = @truncate(id),
                .device = @truncate(id >> 16),
                .bus = @intCast(bus),
                .dev = d,
                .func = n,
                .config = f,
                .base = base,
                .size = size,
                .above = above,
            };
            self.count += 1;
        }

        /// The function's memory accesses off for good.
        pub fn stopDma(self: *Self, config: u32) void {
            self.command(config, 0x0400);
        }
    };
}

test {
    _ = @import("vmd_test.sig");
}
