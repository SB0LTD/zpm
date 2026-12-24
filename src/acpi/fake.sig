//! A simulated laptop for the ACPI tests: memory, ports, ACPI's fixed
//! registers, an embedded controller, and the mailbox and index ports that
//! ASUS firmware puts in front of its own. What it accepts comes from the
//! ACPI specification (chapters 4 and 12) and from published ASUS tables,
//! not from the driver: anything out of order is counted in `errors`.
//!
//! And an AML assembler, enough to write tables by hand.

const std = @import("std");
const laptop = @import("laptop.sig");
const ec = @import("ec.sig");

pub const Machine = struct {
    now: u64 = 0,
    slept: u64 = 0,
    ticks: u32 = 0,
    errors: u32 = 0,
    /// The line here that found the last one.
    error_line: u32 = 0,
    /// What the FADT's ACPI_ENABLE is.
    enable_value: u8 = 0xa0,
    refuse_lock: bool = false,
    lock_held: bool = false,
    lock_taken: u32 = 0,

    pages: [64]struct { number: u64, data: [4096]u8 } = undefined,
    page_count: usize = 0,
    /// Reads and writes below this are RAM of the system: never AML's.
    ram_end: u64 = 0x1000_0000,

    pci: [16]struct { at: u64, value: u8 } = undefined,
    pci_count: usize = 0,

    // The fixed hardware, at 0x1800 as Tiger Lake has it.
    pm_status: u16 = 0,
    pm_enable: u16 = 0x0321,
    pm_control: u16 = 0,
    gpe0: u16 = 0x1860,
    gpe_enable: [16]u8 = @splat(0xff),
    /// The firmware answers ACPI_ENABLE this much later (0: never).
    enable_after: u64 = 2_000,
    enable_at: u64 = 0,

    // The embedded controller.
    has_ec: bool = true,
    ram: [256]u8 = @splat(0),
    /// How long it takes a byte, and an answer.
    ec_us: u64 = 40,
    ec_dead: bool = false,
    command: u8 = 0,
    got: [2]u8 = undefined,
    got_n: u8 = 0,
    busy_until: u64 = 0,
    out: ?u8 = null,
    out_at: u64 = 0,
    events: [16]u8 = undefined,
    event_count: usize = 0,
    ec_reads: u32 = 0,
    ec_writes: u32 = 0,

    // ASUS: SMI 0x9C on a mailbox in memory, index ports 0x381 to 0x383.
    mailbox: u64 = 0,
    asus_ram: [256]u8 = @splat(0),
    asus_bank: u8 = 0,
    asus_index: u8 = 0,
    pins: [32]u8 = @splat(1),
    key_light: ?u8 = null,
    smis: u32 = 0,

    log: [16384]u8 = undefined,
    log_n: usize = 0,
    keys: [32]laptop.Key = undefined,
    key_n: usize = 0,

    fn me(ctx: *anyopaque) *Machine {
        return @ptrCast(@alignCast(ctx));
    }

    pub fn system(m: *Machine) laptop.System {
        return .{
            .ctx = m,
            .port_in = portIn,
            .port_out = portOut,
            .mem_read = memRead,
            .mem_write = memWrite,
            .pci_read = pciRead,
            .pci_write = pciWrite,
            .now = nowOf,
            .sleep = sleepOf,
            .tick = tickOf,
            .global_lock = lockOf,
            .log = logOf,
            .key = keyOf,
        };
    }

    fn nowOf(ctx: *anyopaque) u64 {
        me(ctx).now += 1;
        return me(ctx).now;
    }
    fn sleepOf(ctx: *anyopaque, us: u64) void {
        me(ctx).now += us;
        me(ctx).slept += us;
    }
    fn tickOf(ctx: *anyopaque) void {
        me(ctx).ticks += 1;
    }
    fn lockOf(ctx: *anyopaque, take: bool) bool {
        const m = me(ctx);
        if (take == m.lock_held) m.fault(@src().line);
        if (take and m.refuse_lock) return false;
        m.lock_held = take;
        if (take) m.lock_taken += 1;
        return true;
    }
    fn logOf(ctx: *anyopaque, s: []const u8) void {
        const m = me(ctx);
        const n = @min(s.len, m.log.len - m.log_n);
        @memcpy(m.log[m.log_n..][0..n], s[0..n]);
        m.log_n += n;
    }
    pub fn logged(m: *const Machine, s: []const u8) bool {
        return std.mem.indexOf(u8, m.log[0..m.log_n], s) != null;
    }
    fn keyOf(ctx: *anyopaque, k: laptop.Key) void {
        const m = me(ctx);
        if (m.key_n < m.keys.len) {
            m.keys[m.key_n] = k;
            m.key_n += 1;
        }
    }
    /// The keys since the last look.
    pub fn takeKeys(m: *Machine) []const laptop.Key {
        defer m.key_n = 0;
        return m.keys[0..m.key_n];
    }

    // ── Memory ──────────────────────────────────────────────────────────

    pub fn at(m: *Machine, address: u64) *u8 {
        const page = address >> 12;
        for (m.pages[0..m.page_count]) |*p| if (p.number == page) return &p.data[@intCast(address & 0xfff)];
        std.debug.assert(m.page_count < m.pages.len);
        const p = &m.pages[m.page_count];
        m.page_count += 1;
        p.number = page;
        @memset(&p.data, 0);
        return &p.data[@intCast(address & 0xfff)];
    }
    pub fn poke(m: *Machine, address: u64, b: []const u8) void {
        for (b, 0..) |x, i| m.at(address + i).* = x;
    }
    fn memRead(ctx: *anyopaque, address: u64, bits: u8) ?u64 {
        const m = me(ctx);
        if (address < m.ram_end) return null;
        var v: u64 = 0;
        for (0..bits / 8) |i| v |= @as(u64, m.at(address + i).*) << @intCast(i * 8);
        return v;
    }
    fn memWrite(ctx: *anyopaque, address: u64, bits: u8, v: u64) bool {
        const m = me(ctx);
        if (address < m.ram_end) return false;
        for (0..bits / 8) |i| m.at(address + i).* = @truncate(v >> @intCast(i * 8));
        return true;
    }
    pub fn setPci(m: *Machine, address: u64, v: u8) void {
        m.pci[m.pci_count] = .{ .at = address, .value = v };
        m.pci_count += 1;
    }
    fn pciRead(ctx: *anyopaque, address: u64, bits: u8) ?u64 {
        const m = me(ctx);
        var v: u64 = 0;
        for (0..bits / 8) |i| {
            for (m.pci[0..m.pci_count]) |p| if (p.at == address + i) {
                v |= @as(u64, p.value) << @intCast(i * 8);
            };
        }
        return v;
    }
    fn pciWrite(_: *anyopaque, _: u64, _: u8, _: u64) bool {
        return true;
    }

    // ── Ports ───────────────────────────────────────────────────────────

    fn portIn(ctx: *anyopaque, port: u16, bits: u8) u32 {
        const m = me(ctx);
        m.now += 1;
        return switch (port) {
            0x62 => m.dataIn(),
            0x66 => m.status(),
            0x383 => if (m.asus_bank == 0xc9) m.asus_ram[m.asus_index] else 0xff,
            0x1800 => if (bits == 16) m.pm_status else m.wrong(),
            0x1802 => if (bits == 16) m.pm_enable else m.wrong(),
            0x1804 => blk: {
                if (m.enable_at != 0 and m.now >= m.enable_at) m.pm_control |= 1;
                break :blk if (bits == 16) m.pm_control else m.wrong();
            },
            else => 0,
        };
    }

    fn portOut(ctx: *anyopaque, port: u16, bits: u8, v: u32) void {
        const m = me(ctx);
        m.now += 1;
        switch (port) {
            0x62 => m.dataOut(@truncate(v)),
            0x66 => m.commandOut(@truncate(v)),
            0xb2 => if (v == m.enable_value) {
                // (an event still enabled would interrupt from here on)
                if (m.pm_enable != 0 or !std.mem.allEqual(u8, &m.gpe_enable, 0)) m.fault(@src().line);
                if (m.enable_after != 0) m.enable_at = m.now + m.enable_after;
            } else if (v == 0x9c) m.mailboxCall(),
            0x381 => m.asus_bank = @truncate(v),
            0x382 => m.asus_index = @truncate(v),
            0x383 => {
                if (m.asus_bank == 0xc9) m.asus_ram[m.asus_index] = @truncate(v) else m.fault(@src().line);
            },
            0x1800 => if (bits == 16) {
                m.pm_status &= ~@as(u16, @truncate(v));
            } else {
                m.fault(@src().line);
            },
            0x1802 => if (bits == 16) {
                m.pm_enable = @truncate(v);
            } else {
                m.fault(@src().line);
            },
            else => if (port >= m.gpe0 + 16 and port < m.gpe0 + 32) {
                m.gpe_enable[port - m.gpe0 - 16] = @truncate(v);
            },
        }
    }

    fn fault(m: *Machine, line: u32) void {
        m.errors += 1;
        m.error_line = line;
    }

    fn wrong(m: *Machine) u32 {
        m.fault(@src().line);
        return 0xffff_ffff;
    }

    // ── The embedded controller ─────────────────────────────────────────

    /// An event, as the controller raises it. In legacy mode the firmware
    /// takes it itself and the system never sees it.
    pub fn raise(m: *Machine, q: u8) void {
        if (m.pm_control & 1 == 0) return;
        m.events[m.event_count] = q;
        m.event_count += 1;
    }

    fn status(m: *Machine) u8 {
        if (!m.has_ec) return 0xff;
        var s: u8 = 0;
        if (m.now < m.busy_until or m.ec_dead) s |= ec.IBF;
        if (m.out != null and m.now >= m.out_at) s |= ec.OBF;
        if (m.event_count > 0) s |= ec.SCI_EVT;
        return s;
    }
    fn answer(m: *Machine, v: u8) void {
        m.out = v;
        m.out_at = m.now + m.ec_us;
        m.command = 0;
    }
    fn commandOut(m: *Machine, v: u8) void {
        if (m.status() & ec.IBF != 0 or m.out != null) m.fault(@src().line);
        m.command = v;
        m.got_n = 0;
        m.busy_until = m.now + m.ec_us;
        switch (v) {
            ec.READ, ec.WRITE => {},
            ec.QUERY => {
                if (m.event_count == 0) return m.answer(0);
                m.answer(m.events[0]);
                m.event_count -= 1;
                std.mem.copyForwards(u8, m.events[0..m.event_count], m.events[1..][0..m.event_count]);
            },
            else => m.fault(@src().line),
        }
    }
    fn dataOut(m: *Machine, v: u8) void {
        if (m.status() & ec.IBF != 0 or m.command == 0) {
            m.fault(@src().line);
            return;
        }
        m.got[m.got_n] = v;
        m.got_n += 1;
        m.busy_until = m.now + m.ec_us;
        if (m.command == ec.READ) {
            m.ec_reads += 1;
            m.answer(m.ram[v]);
        } else if (m.got_n == 2) {
            m.ec_writes += 1;
            m.ram[m.got[0]] = v;
            m.command = 0;
        }
    }
    fn dataIn(m: *Machine) u8 {
        if (m.status() & ec.OBF == 0) {
            m.fault(@src().line);
            return 0;
        }
        defer m.out = null;
        return m.out.?;
    }

    // ── The ASUS mailbox: byte 7 is the error, 8 the command 0xFF, then
    // the operation and its operands; the answer comes in byte 9 ─────────

    fn mailboxCall(m: *Machine) void {
        m.smis += 1;
        if (m.mailbox == 0) return;
        const op = m.at(m.mailbox + 9).*;
        const a = m.at(m.mailbox + 10).*;
        if (m.at(m.mailbox + 8).* != 0xff or m.at(m.mailbox).* != 0x30) {
            m.fault(@src().line);
            return;
        }
        switch (op) {
            0xe0 => m.at(m.mailbox + 9).* = m.pins[a & 31],
            0x9e => if (a == 0x1f) {
                m.key_light = m.at(m.mailbox + 12).*;
            },
            else => m.at(m.mailbox + 9).* = 0,
        }
        m.at(m.mailbox + 7).* = 0;
    }
};

// ── An assembler ────────────────────────────────────────────────────────────

pub const Asm = struct {
    buf: [16384]u8 = undefined,
    n: usize = 0,

    /// A table's header (its length and checksum come with `table`).
    pub fn begin(sig: *const [4]u8, revision: u8) Asm {
        var a = Asm{};
        a.raw(sig);
        a.raw(&.{ 0, 0, 0, 0, revision, 0 });
        a.raw("FAKE  " ++ "LAPTOP  " ++ "\x01\x00\x00\x00" ++ "HAND" ++ "\x01\x00\x00\x00");
        return a;
    }
    pub fn table(a: *Asm) []const u8 {
        std.mem.writeInt(u32, a.buf[4..8], @intCast(a.n), .little);
        a.buf[9] = 0;
        var sum: u8 = 0;
        for (a.buf[0..a.n]) |b| sum +%= b;
        a.buf[9] = 0 -% sum;
        return a.buf[0..a.n];
    }
    pub fn raw(a: *Asm, b: []const u8) void {
        @memcpy(a.buf[a.n..][0..b.len], b);
        a.n += b.len;
    }
    /// Any mix of bytes (integers), strings of byte code and names.
    pub fn put(a: *Asm, parts: anytype) void {
        inline for (parts) |p| {
            switch (@typeInfo(@TypeOf(p))) {
                .comptime_int, .int => a.raw(&.{@intCast(p)}),
                else => a.raw(p),
            }
        }
    }
    /// An operator with a PkgLength; `end` closes it.
    pub fn open(a: *Asm, op: []const u8) usize {
        a.raw(op);
        a.raw(&.{ 0x80, 0, 0 });
        return a.n - 3;
    }
    pub fn end(a: *Asm, from: usize) void {
        const len = a.n - from;
        a.buf[from] = 0x80 | @as(u8, @intCast(len & 15));
        a.buf[from + 1] = @truncate(len >> 4);
        a.buf[from + 2] = @truncate(len >> 12);
    }
    /// A field unit: its name and its width in bits (under 4096).
    pub fn unit(a: *Asm, name: []const u8, bits: u16) void {
        a.raw(name);
        a.width(bits);
    }
    pub fn gap(a: *Asm, bits: u16) void {
        a.raw(&.{0});
        a.width(bits);
    }
    fn width(a: *Asm, bits: u16) void {
        a.raw(&.{ 0x40 | @as(u8, @intCast(bits & 15)), @intCast(bits >> 4) });
    }
    pub fn method(a: *Asm, name: []const u8, args: u8) usize {
        const m = a.open(&.{0x14});
        a.raw(name);
        a.raw(&.{args});
        return m;
    }
};

pub fn word(v: u16) [3]u8 {
    return .{ 0x0b, @truncate(v), @truncate(v >> 8) };
}
pub fn dword(v: u32) [5]u8 {
    var b: [5]u8 = undefined;
    b[0] = 0x0c;
    std.mem.writeInt(u32, b[1..5], v, .little);
    return b;
}

/// A FADT with its registers where Machine has them.
pub fn fadt() [276]u8 {
    var t: [276]u8 = @splat(0);
    @memcpy(t[0..4], "FACP");
    std.mem.writeInt(u32, t[4..8], t.len, .little);
    std.mem.writeInt(u32, t[48..52], 0xb2, .little);
    t[52] = 0xa0;
    t[53] = 0xa1;
    std.mem.writeInt(u32, t[56..60], 0x1800, .little);
    std.mem.writeInt(u32, t[64..68], 0x1804, .little);
    std.mem.writeInt(u32, t[80..84], 0x1860, .little);
    t[88] = 4;
    t[89] = 2;
    t[92] = 0x20;
    std.mem.writeInt(u32, t[112..116], 0x0023_c4e5, .little);
    return t;
}
