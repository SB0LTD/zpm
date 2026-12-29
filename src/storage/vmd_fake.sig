//! A pretend VMD with a small PCI tree behind it, for tests. It routes
//! configuration cycles and memory addresses through the bridges exactly as
//! they are programmed (PCI-to-PCI Bridge specification 1.2), so a device is
//! only reached when every bridge above it lets it through.
const std = @import("std");

pub const Tree = struct {
    pub const Bar = struct { size: u32 = 0, wide: bool = false, io: bool = false };
    pub const Node = struct {
        parent: ?usize = null, // a bridge's index; null: the root bus
        root: u1 = 0,
        dev: u5 = 0,
        func: u3 = 0,
        multi: bool = false,
        id: u32 = 0x5002_15b7,
        class: u32 = 0x010802,
        bars: [6]Bar = @splat(.{}),
        is_bridge: bool = false,
        /// A port's Slot Capabilities.
        slot: u32 = 0,
        /// Asleep (D3hot) as the firmware left it, and its link's state.
        asleep: bool = false,
        /// It answers only this long after its bridge is numbered; null:
        /// at once.
        slow: ?u64 = null,
        regs: [64]u32 = @splat(0),
        numbered_at: ?u64 = null,
    };

    nodes: []Node,
    config_bytes: u64 = 32 << 20,
    window: u64 = 0x5000_0000,
    window_bytes: u64 = 32 << 20,
    vmcap: u32 = 1,
    vmconfig: u32 = 0,
    ranges: [2]u32 = .{ 0, 0 },
    split: u32 = 0,
    gone: bool = false,
    now: u64 = 1000,
    wrong: ?[]const u8 = null,
    detail: u64 = 0,
    unread: ?u32 = null,

    fn fault(t: *Tree, why: []const u8, detail: u64) void {
        if (t.wrong != null) return;
        t.wrong = why;
        t.detail = detail;
    }

    /// Fills in what the hardware (and a firmware's old settings) says.
    pub fn build(t: *Tree) void {
        for (t.nodes) |*n| {
            n.regs[0] = n.id;
            n.regs[1] = 0x0010_0000;
            n.regs[2] = (if (n.is_bridge) 0x060400 else n.class) << 8;
            n.regs[3] = ((@as(u32, if (n.is_bridge) 1 else 0) | @as(u32, if (n.multi) 0x80 else 0)) << 16) | 0x10;
            n.regs[0x34 / 4] = 0x40;
            n.regs[0x40 / 4] = 0x0003_6001; // power management, then PCI Express
            n.regs[0x44 / 4] = if (n.asleep) 0x8003 else 0;
            n.regs[0x60 / 4] = 0x0142_0010;
            n.regs[0x74 / 4] = n.slot;
            if (n.is_bridge) {
                // The firmware's leavings: everything open, numbered wrongly.
                n.regs[0x18 / 4] = 0x2005_0500;
                n.regs[0x20 / 4] = 0xfff0_0000;
                n.regs[0x24 / 4] = 0xfff1_0001;
                n.regs[1] |= 7;
            } else {
                for (n.bars, 0..) |b, i| if (b.size != 0) {
                    n.regs[4 + i] = if (b.io) 0x3001 else 0x5000_0000 | @as(u32, if (b.wide) 4 else 0);
                };
                n.regs[1] |= 6;
            }
        }
        for (t.nodes) |n| if (n.parent) |p| {
            if (n.is_bridge) { // a switch: its upstream port has no slot
                t.nodes[p].regs[0x60 / 4] = 0x0052_0010;
                continue;
            }
            t.nodes[p].regs[(0x60 + 0x10) / 4] |= 1 << 29; // the link is up
            t.nodes[p].regs[(0x60 + 0x18) / 4] |= 1 << 22;
        };
    }

    pub fn first(t: *const Tree) u32 {
        return switch ((t.vmconfig >> 8) & 3) {
            0 => 0,
            1 => 0x80,
            else => 0xe0,
        };
    }
    fn rootBus(t: *const Tree, n: *const Node) u32 {
        return if ((t.vmconfig >> 8) & 3 == 3) t.ranges[n.root] & 0xff else t.first();
    }

    fn awake(n: *const Node) bool {
        return n.regs[0x44 / 4] & 3 == 0;
    }

    /// The bus a node is on, when configuration cycles for it get there.
    fn busOf(t: *Tree, n: *Node) ?u32 {
        const p = n.parent orelse return t.rootBus(n);
        const b = &t.nodes[p];
        const above = t.busOf(b) orelse return null;
        if (!awake(b)) return null;
        const v = b.regs[0x18 / 4];
        const secondary = (v >> 8) & 0xff;
        const subordinate = (v >> 16) & 0xff;
        if (secondary <= above or subordinate < secondary) return null;
        // Each bridge above must pass this bus on.
        var up = b;
        while (up.parent) |q| {
            up = &t.nodes[q];
            const w = up.regs[0x18 / 4];
            if (secondary < (w >> 8) & 0xff or secondary > (w >> 16) & 0xff) return null;
        }
        return secondary;
    }

    fn find(t: *Tree, at: u32) ?*Node {
        const bus = (at >> 20) + t.first();
        const dev = (at >> 15) & 31;
        const func = (at >> 12) & 7;
        var hit: ?*Node = null;
        for (t.nodes) |*n| {
            if (n.dev != dev or n.func != func) continue;
            if (t.busOf(n) != bus) continue;
            if (hit != null) t.fault("two buses with one number", bus);
            hit = n;
        }
        return hit;
    }

    fn step(t: *Tree) void {
        t.now += 1;
    }
    pub fn nowUs(t: *Tree) u64 {
        t.step();
        return t.now;
    }
    pub fn delay(t: *Tree, us: u64) void {
        t.now += us;
    }
    pub fn relax(t: *Tree) void {
        t.now += 10;
    }

    pub fn own32(t: *Tree, at: u32) u32 {
        if (t.gone) return 0xffff_ffff;
        return switch (at) {
            0 => 0x9a0b_8086,
            0x40 => t.vmcap,
            0x44 => t.vmconfig,
            0xc8 => t.ranges[0],
            0xcc => t.ranges[1],
            0xd0 => t.split,
            else => 0,
        };
    }

    pub fn read32(t: *Tree, at: u32) u32 {
        t.step();
        if (at >= t.config_bytes or at & 3 != 0) t.fault("outside the configuration window", at);
        if (t.unread) |u| if (u == at) {
            t.unread = null;
        };
        const n = t.find(at) orelse return 0xffff_ffff;
        if (n.slow) |us| {
            const since = n.numbered_at orelse blk: {
                n.numbered_at = t.now;
                break :blk t.now;
            };
            if (t.now - since < us) return if (at & 0xfff == 0) 0xffff_0001 else 0xffff_ffff;
        }
        if (at & 0xfff >= 0x100) return 0;
        return n.regs[(at & 0xfff) / 4];
    }

    pub fn write16(t: *Tree, at: u32, v: u16) void {
        if (at & 1 != 0) t.fault("a word at an odd address", at);
        const n = t.find(at) orelse return t.fault("a write to nothing", at);
        const old = n.regs[(at & 0xffc) / 4];
        const shift: u5 = @intCast((at & 2) * 8);
        t.store(n, at, @as(u32, 0xffff) << shift, @as(u32, v) << shift, old);
    }
    pub fn write32(t: *Tree, at: u32, v: u32) void {
        const n = t.find(at) orelse return t.fault("a write to nothing", at);
        t.store(n, at, 0xffff_ffff, v, n.regs[(at & 0xffc) / 4]);
    }

    fn store(t: *Tree, n: *Node, at: u32, mask: u32, v: u32, old: u32) void {
        t.step();
        if (t.unread) |u| t.fault("a posted write that was not read back", u);
        t.unread = at & ~@as(u32, 3);
        const r = (at & 0xffc) / 4;
        var new = (old & ~mask) | (v & mask);
        const decoding = n.regs[1] & 3 != 0;
        switch (r) {
            1 => {
                if (v & mask & 0xffff_0000 != 0) t.fault("status bits written", v);
                new = (new & 0x0000_ffff) | (old & 0xffff_0000);
            },
            4...9 => if (n.is_bridge) {
                if (r == 7 and mask & 0xffff_0000 != 0) t.fault("a bridge's secondary status written", v);
                if (r >= 8 and decoding) t.fault("a bridge's window moved while it is open", at);
                if (r == 4 or r == 5) t.fault("a bridge's own BAR", at);
            } else {
                const i = r - 4;
                if (decoding) t.fault("a BAR moved while it is decoded", at);
                if (i > 0 and n.bars[i - 1].wide) {
                    // the upper half of the one below
                } else if (n.bars[i].io) {
                    t.fault("an I/O BAR touched", at);
                } else {
                    const size = n.bars[i].size;
                    new = if (size == 0) 0 else (new & ~(size - 1) & 0xffff_fff0) | @as(u32, if (n.bars[i].wide) 4 else 0);
                }
            },
            0x30 / 4 => if (!n.is_bridge) t.fault("an expansion ROM touched", at), // (a bridge: upper I/O)
            0xa, 0xb => {},
            0x44 / 4 => if (v & 3 != 0) t.fault("put to sleep", v),
            else => t.fault("a register nobody needs to write", at),
        }
        n.regs[r] = new;
    }

    /// Which BAR answers at `address`, coming from the processor.
    pub fn claim(t: *Tree, address: u64) ?struct { node: usize, bar: usize } {
        if (address < t.window or address >= t.window + t.window_bytes) return null;
        var hit: ?@TypeOf(t.claim(0).?) = null;
        for (t.nodes, 0..) |*n, k| {
            if (n.is_bridge or n.regs[1] & 2 == 0) continue;
            var up = n.parent;
            const open = while (up) |p| {
                const b = &t.nodes[p];
                const w = b.regs[0x20 / 4];
                const from = @as(u64, w & 0xfff0) << 16;
                const to = (@as(u64, (w >> 16) & 0xfff0) << 16) | 0xfffff;
                if (b.regs[1] & 2 == 0 or address < from or address > to) break false;
                up = b.parent;
            } else true;
            if (!open) continue;
            for (n.bars, 0..) |b, i| {
                if (b.size == 0 or b.io) continue;
                var base: u64 = n.regs[4 + i] & 0xffff_fff0;
                if (b.wide) base |= @as(u64, n.regs[5 + i]) << 32;
                if (address >= base and address < base + b.size) {
                    if (hit != null) t.fault("two devices at one address", address);
                    hit = .{ .node = k, .bar = i };
                }
            }
        }
        return hit;
    }

    /// Its memory accesses reach the processor.
    pub fn masters(t: *Tree, k: usize) bool {
        var n: ?usize = k;
        while (n) |i| {
            if (t.nodes[i].regs[1] & 4 == 0) return false;
            n = t.nodes[i].parent;
        }
        return true;
    }
};
