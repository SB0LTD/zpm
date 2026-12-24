//! ACPI's fixed hardware (ACPI 6.5, chapter 4), from the FADT: the switch
//! from legacy to ACPI mode, and the power button.
//!
//! In legacy mode the firmware's own SMI handler takes the power button and
//! the embedded controller's events. In ACPI mode the operating system gets
//! them: here by reading status bits, with every enable bit clear, so the
//! ACPI interrupt (SCI) never fires.

const std = @import("std");

pub const SCI_EN: u16 = 1 << 0; // PM1 control
pub const PWRBTN: u16 = 1 << 8; // PM1 status and enable
pub const SLPBTN: u16 = 1 << 9;

pub const Fadt = struct {
    smi_command: u16 = 0,
    acpi_enable: u8 = 0,
    pm1a_event: u16 = 0,
    pm1b_event: u16 = 0,
    pm1a_control: u16 = 0,
    pm1_event_len: u8 = 0,
    gpe0: u16 = 0,
    gpe0_len: u8 = 0,
    gpe1: u16 = 0,
    gpe1_len: u8 = 0,
    flags: u32 = 0,
    facs: u64 = 0,

    /// No fixed hardware at all (flag HW_REDUCED_ACPI).
    pub fn reduced(f: *const Fadt) bool {
        return f.flags & (1 << 20) != 0;
    }

    /// The power button is not the fixed one but a device (flag PWR_BUTTON).
    pub fn buttonIsDevice(f: *const Fadt) bool {
        return f.flags & (1 << 4) != 0;
    }
};

pub fn parse(t: []const u8) ?Fadt {
    if (t.len < 116 or !std.mem.eql(u8, t[0..4], "FACP")) return null;
    return .{
        .smi_command = @truncate(rd(u32, t, 48)),
        .acpi_enable = t[52],
        .pm1a_event = block(t, 56, 148),
        .pm1b_event = block(t, 60, 160),
        .pm1a_control = block(t, 64, 172),
        .pm1_event_len = t[88],
        .gpe0 = block(t, 80, 220),
        .gpe0_len = t[92],
        .gpe1 = block(t, 84, 232),
        .gpe1_len = t[93],
        .flags = rd(u32, t, 112),
        .facs = blk: {
            const x: u64 = if (t.len >= 140) rd(u64, t, 132) else 0;
            break :blk if (x != 0) x else rd(u32, t, 36);
        },
    };
}

fn rd(comptime T: type, t: []const u8, at: usize) T {
    return std.mem.readInt(T, t[at..][0..@sizeOf(T)], .little);
}

/// A register block's port: the extended address when it is given and in
/// I/O space, else the old one.
fn block(t: []const u8, old: usize, wide: usize) u16 {
    if (t.len >= wide + 12 and t[wide] == 1) {
        const a = rd(u64, t, wide + 4);
        if (a != 0 and a <= 0xffff) return @intCast(a);
    }
    const a = rd(u32, t, old);
    return if (a <= 0xffff) @intCast(a) else 0;
}

pub const Io = struct {
    ctx: *anyopaque,
    in: *const fn (ctx: *anyopaque, port: u16, bits: u8) u32,
    out: *const fn (ctx: *anyopaque, port: u16, bits: u8, value: u32) void,
    now: *const fn (ctx: *anyopaque) u64,
    sleep: *const fn (ctx: *anyopaque, us: u64) void,
};

pub const Mode = enum {
    /// The firmware had it on already.
    already,
    switched,
    /// Hardware-reduced ACPI: there is no legacy mode.
    hardware_reduced,
    /// No SMI command to switch with, or no control register.
    no_switch,
    /// Asked, and SCI_EN never came.
    refused,

    pub fn acpi(m: Mode) bool {
        return m != .refused and m != .no_switch;
    }
};

/// Every GPE and fixed event off: their status is read, no interrupt wanted.
fn mask(f: *const Fadt, io: Io) void {
    const half = f.pm1_event_len / 2;
    if (half >= 2) {
        if (f.pm1a_event != 0) io.out(io.ctx, f.pm1a_event + half, 16, 0);
        if (f.pm1b_event != 0) io.out(io.ctx, f.pm1b_event + half, 16, 0);
    }
    for ([_]u16{ f.gpe0, f.gpe1 }, [_]u8{ f.gpe0_len, f.gpe1_len }) |at, len| {
        if (at == 0) continue;
        for (len / 2..len) |i| io.out(io.ctx, at + @as(u16, @intCast(i)), 8, 0);
    }
}

/// ACPI mode on (3 seconds at most, as the firmware may need).
pub fn enable(f: *const Fadt, io: Io) Mode {
    if (f.reduced()) return .hardware_reduced;
    if (f.pm1a_control == 0) return .no_switch;
    const was = io.in(io.ctx, f.pm1a_control, 16) & SCI_EN != 0;
    if (!was and (f.smi_command == 0 or f.acpi_enable == 0)) return .no_switch;
    mask(f, io);
    if (!was) {
        io.out(io.ctx, f.smi_command, 8, f.acpi_enable);
        const from = io.now(io.ctx);
        while (io.in(io.ctx, f.pm1a_control, 16) & SCI_EN == 0) {
            if (io.now(io.ctx) -% from > 3_000_000) return .refused;
            io.sleep(io.ctx, 1000);
        }
        // (the switch may have set some again)
        mask(f, io);
    }
    // A press from before counts for the old mode.
    _ = pressed(f, io);
    return if (was) .already else .switched;
}

/// The fixed power button was pressed since the last look.
pub fn pressed(f: *const Fadt, io: Io) bool {
    if (f.reduced() or f.pm1_event_len < 4) return false;
    var hit = false;
    for ([_]u16{ f.pm1a_event, f.pm1b_event }) |at| {
        if (at == 0) continue;
        const s = io.in(io.ctx, at, 16);
        if (s == 0xffff or s & PWRBTN == 0) continue;
        io.out(io.ctx, at, 16, PWRBTN); // (written 1 to clear; the others stay)
        hit = true;
    }
    return hit;
}
