const std = @import("std");
const bl = @import("intel_backlight.sig");
const Gpu = @import("intel_backlight_fake.sig").Gpu;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Light = bl.Backlight(Gpu);

fn sunrise() Gpu {
    // 24 MHz / 16 / 1500: 1 kHz
    return .{ .joined = true, .period = .{ 1500, 0 }, .duty = .{ 750, 0 } };
}

test "the chipset picks the layout" {
    try expectEqual(bl.Pch.tgp, bl.pchOf(0xa082).?); // the ZenBook UX425EA's
    try expectEqual(bl.Pch.cnp, bl.pchOf(0x0284).?); // Comet Lake-U
    try expectEqual(bl.Pch.spt, bl.pchOf(0x9d48).?); // Kaby Lake-U
    try expectEqual(bl.Pch.icp, bl.pchOf(0x3482).?); // Ice Lake-U
    try expectEqual(bl.Pch.tgp, bl.pchOf(0x7a0c).?); // Raptor Lake-HX (Legion 5)
    try expect(bl.pchOf(0x2918) == null); // QEMU's q35
    try expect(bl.pchOf(0x7e02) == null); // Meteor Lake: another block
    try expect(bl.pchOf(0x9cc3) == null); // Broadwell
}

test "takes over an active PWM, and only its duty changes" {
    for ([_]bl.Pch{ .spt, .cnp, .icp, .tgp }) |pch| {
        var g: Gpu = if (pch == .spt) sunrise() else .{};
        var d: Light = .{ .io = &g, .pch = pch };
        try expectEqual(bl.Source.pwm, d.probe(null));
        try expectEqual(@as(u32, if (pch == .spt) 1000 else 200), d.blocks[0].hz);
        try expectEqual(@as(u32, 500), g.light());
        const before = g;
        try expect(d.set(0.8));
        try expectEqual(@as(u32, 800), g.light());
        try expectEqual(@as(f32, 0.8), d.get().?);
        try expectEqual(before.ctl, g.ctl);
        try expectEqual(before.period, g.period);
        try expectEqual(before.pp_control, g.pp_control);
        try expect(d.set(1) and g.light() == 1000);
        try expectEqual(@as(u32, 0), g.broken);
    }
}

test "never dark by brightness, whatever is asked" {
    var g: Gpu = .{};
    var d: Light = .{ .io = &g, .pch = .tgp };
    _ = d.probe(null);
    for ([_]f32{ 0, -1, 0.01, -std.math.inf(f32) }) |v| {
        try expect(d.set(v));
        try expectEqual(@as(u32, 50), g.light());
    }
    try expect(!d.set(std.math.nan(f32)));
    try expect(d.set(9) and g.light() == 1000);
    try expectEqual(@as(u32, 0), g.broken);
}

test "anything but an active PWM is left alone" {
    const Case = struct { bl.Verdict, *const fn (*Gpu) void };
    const cases = [_]Case{
        .{ .pwm_off, &struct {
            fn f(g: *Gpu) void {
                g.ctl[0] = 0;
            }
        }.f },
        .{ .no_period, &struct {
            fn f(g: *Gpu) void {
                g.period[0] = 0;
            }
        }.f },
        .{ .odd_frequency, &struct {
            fn f(g: *Gpu) void {
                g.period[0] = 20;
                g.duty[0] = 10;
            }
        }.f },
        .{ .no_duty, &struct {
            fn f(g: *Gpu) void {
                g.duty[0] = 0;
            }
        }.f },
        .{ .duty_over_period, &struct {
            fn f(g: *Gpu) void {
                g.duty[0] = g.period[0] + 1;
            }
        }.f },
        .{ .panel_off, &struct {
            fn f(g: *Gpu) void {
                g.pp_status[0] = 0;
            }
        }.f },
        .{
            .panel_off,
            &struct {
                fn f(g: *Gpu) void {
                    g.pp_status[0] = 0x9000_000a; // powering up
                }
            }.f,
        },
        .{ .absent, &struct {
            fn f(g: *Gpu) void {
                g.gone = true;
            }
        }.f },
    };
    for (cases) |c| {
        var g: Gpu = .{ .edp = false, .port_a = 0 };
        c[1](&g);
        var d: Light = .{ .io = &g, .pch = .tgp };
        try expectEqual(bl.Source.none, d.probe(null));
        try expectEqual(c[0], bl.judge(d.blocks[0]));
        try expect(d.get() == null and !d.set(0.5));
        try expect(d.sleep(true) and d.sleep(false));
        d.giveBack();
        try expectEqual(@as(u32, 0), g.writes);
    }
}

test "sleep turns the light off by its enable, wake brings the level back" {
    for ([_]bl.Pch{ .spt, .tgp }) |pch| {
        var g: Gpu = if (pch == .spt) sunrise() else .{};
        var d: Light = .{ .io = &g, .pch = pch };
        _ = d.probe(null);
        try expect(d.set(0.3) and d.sleep(true));
        try expectEqual(@as(u32, 0), g.light());
        try expect(g.pp_control[0] & 1 != 0); // (the panel keeps its power)
        // A key asleep changes what the wake shows, not the dark screen.
        try expect(d.set(0.6));
        try expectEqual(@as(u32, 0), g.light());
        try expect(d.sleep(false));
        try expectEqual(@as(u32, 600), g.light());
        try expect(d.sleep(false)); // (twice is once)
        try expectEqual(@as(u32, 0), g.broken);
    }
}

test "without the enable bit, sleep is duty 0" {
    var g: Gpu = .{};
    g.pp_control[0] &= ~@as(u32, 4);
    var d: Light = .{ .io = &g, .pch = .tgp };
    _ = d.probe(null);
    try expect(d.sleep(true));
    try expectEqual(@as(u32, 0), g.duty[0]);
    try expect(d.sleep(false));
    try expectEqual(@as(u32, 48_000), g.duty[0]);
    try expect(g.pp_control[0] & 4 == 0);
}

test "a wake that did not take says so, and the next one does it" {
    var g: Gpu = .{};
    var d: Light = .{ .io = &g, .pch = .tgp };
    _ = d.probe(null);
    _ = d.sleep(true);
    g.pin_stuck = true;
    try expect(!d.sleep(false));
    try expect(d.dark);
    g.pin_stuck = false;
    try expect(d.sleep(false));
    try expectEqual(@as(u32, 500), g.light());
}

test "a restart finds the firmware's level, asleep or not" {
    for ([_]bool{ false, true }) |asleep| {
        var g: Gpu = .{};
        var d: Light = .{ .io = &g, .pch = .tgp };
        _ = d.probe(null);
        _ = d.set(0.1);
        if (asleep) _ = d.sleep(true);
        d.giveBack();
        try expectEqual(@as(u32, 500), g.light());
    }
}

test "another driver's PWM settings are not written over" {
    for ([_]bl.Pch{ .spt, .cnp }) |pch| {
        var g: Gpu = if (pch == .spt) sunrise() else .{};
        var d: Light = .{ .io = &g, .pch = pch };
        _ = d.probe(null);
        g.period[0] = 1200;
        g.duty[0] = 600;
        const writes = g.writes;
        try expect(!d.set(0.9));
        try expectEqual(writes, g.writes);
        try expectEqual(@as(u32, 500), g.light());
    }
}

test "the second PWM counts only where its pins are muxed" {
    var g: Gpu = .{ .edp = false };
    g.ctl = .{ 0, 0x8000_0000 };
    g.period[1] = 1000;
    g.duty[1] = 250;
    g.pp_status = .{ 0, 0x8000_0008 };
    g.pp_control = .{ 0, 5 };
    var d: Light = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.none, d.probe(null));
    g.second_muxed = true;
    d = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.pwm, d.probe(null));
    try expect(d.set(0.5) and g.light() == 500);
    try expect(d.sleep(true) and g.light() == 0 and d.sleep(false) and g.light() == 500);
    try expectEqual(@as(u32, 0), g.broken);
    // Both running: a guess would be one; the firmware's table is not.
    g.ctl[0] = 0x8000_0000;
    g.pp_status[0] = 0x8000_0008;
    d = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.none, d.probe(null));
    d = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.pwm, d.probe(.{ .panel = 0, .method = 2, .controller = 1, .pwm_hz = 200, .active_low = false }));
    try expectEqual(@as(u8, 1), d.controller);
}

test "a panel that takes its level over AUX" {
    for ([_]u8{ 8, 12, 16 }) |bits| {
        var g: Gpu = .{};
        g.auxPanel(bits, if (bits == 8) 128 else @intCast((@as(u32, 1) << @intCast(bits)) / 2));
        var d: Light = .{ .io = &g, .pch = .tgp };
        try expectEqual(bl.Source.aux, d.probe(null));
        try expect(d.set(1) and g.light() == 1000);
        try expect(d.set(0) and g.light() >= 49 and g.light() <= 60);
        try expect(d.set(0.4));
        const lit = g.light();
        try expect(lit >= 398 and lit <= 402);
        try expect(d.sleep(true) and g.light() == 0);
        try expect(d.sleep(false) and g.light() == lit);
        try expectEqual(@as(u8, 2), g.dpcd[0x721]);
        try expectEqual(@as(u32, 48_000), g.duty[0]);
        try expectEqual(@as(u32, 0), g.well); // (its power request given back)
        try expectEqual(@as(u32, 0), g.broken);
    }
}

test "an AUX panel with only its own switch" {
    var g: Gpu = .{};
    g.auxPanel(12, 2048);
    g.dpcd[0x701] = 1 | 4;
    var d: Light = .{
        .io = &g,
        .pch = .cnp,
    };
    g.bios_well = true;
    try expectEqual(bl.Source.aux, d.probe(null));
    try expect(d.sleep(true) and g.light() == 0 and g.pp_control[0] & 4 != 0);
    // The panel does not answer the wake; the one after works.
    g.losses = 5;
    try expect(!d.sleep(false));
    try expect(d.sleep(false) and g.light() == 500);
    try expectEqual(@as(u32, 0), g.broken);
}

test "AUX: a deferring, lossy, garbled line is asked again" {
    var g: Gpu = .{};
    g.auxPanel(12, 2048);
    g.defers = 2;
    g.garbled = 1;
    g.losses = 1;
    var d: Light = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.aux, d.probe(null));
    try expectEqual(@as(u32, 0), g.broken);
}

test "AUX trouble ends soon, and leaves an active PWM usable" {
    // No answer; no power; busy for good; a chipset whose AUX pins need more.
    for (0..4) |k| {
        var g: Gpu = .{};
        if (k == 0) g.edp = false;
        if (k == 1) g.well_stuck = true;
        if (k == 2) {
            g.aux_stuck = true;
            g.aux_ctl |= 1 << 31;
            g.aux_done_at = 0;
        }
        var d: Light = .{ .io = &g, .pch = if (k == 3) .icp else .tgp };
        const from = g.now;
        try expectEqual(bl.Source.pwm, d.probe(null));
        try expect(g.now - from < 50_000);
        try expectEqual(@as(bl.AuxError, switch (k) {
            0 => error.Timeout,
            2 => error.Busy,
            else => error.NoPower,
        }), d.panel_error.?);
        try expectEqual(@as(u32, 0), g.well);
        try expectEqual(@as(u32, 0), g.broken);
    }
}

test "a panel in a mode nobody here speaks is left alone" {
    var g: Gpu = .{};
    g.auxPanel(12, 2048);
    g.dpcd[0x721] = 1; // presets
    var d: Light = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.none, d.probe(null));
    // Nits, over Intel's own registers.
    g.dpcd[0x721] = 0;
    g.dpcd[0x340] = 1;
    g.dpcd[0x341] = 0x10;
    g.dpcd[0x344] = 0x10;
    d = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.none, d.probe(null));
    try expectEqual(bl.Panel.Mode.nits, d.panel.?.mode());
    // Able to, but left on the pin: the PWM it is.
    g.dpcd[0x344] = 0;
    d = .{ .io = &g, .pch = .tgp };
    try expectEqual(bl.Source.pwm, d.probe(null));
}

test "the firmware's table" {
    var t: [600]u8 = @splat(0);
    @memcpy(t[0..15], "$VBT TIGERLAKE ");
    std.mem.writeInt(u32, t[28..32], 48, .little);
    const b = t[48..];
    @memcpy(b[0..16], "BIOS_DATA_BLOCK ");
    b[16] = 237;
    b[18] = 22;
    std.mem.writeInt(u16, b[20..22], 500, .little);
    // Block 40: the panel type; block 43: six bytes a panel, then levels,
    // then the control method (its low half) and controller.
    b[22] = 40;
    b[23] = 4;
    b[25] = 2;
    b[29] = 43;
    std.mem.writeInt(u16, b[30..32], 305, .little);
    const l = b[32..];
    l[0] = 6;
    l[1 + 12] = 2 | 4;
    std.mem.writeInt(u16, l[1 + 13 ..][0..2], 200, .little);
    l[97 + 16 + 2] = 0x15;
    try expectEqual(bl.Table{ .panel = 2, .method = 5, .controller = 1, .pwm_hz = 200, .active_low = true }, bl.parseVbt(&t).?);
    // Cut anywhere, or nonsense: no answer, no fault.
    for (0..t.len) |n| _ = bl.parseVbt(t[0..n]);
    try expect(bl.parseVbt(t[0..200]) == null);
    b[25] = 0xff;
    try expect(bl.parseVbt(&t) == null);
    var random = std.Random.DefaultPrng.init(7);
    for (0..20_000) |_| {
        var x = t;
        for (0..4) |_| x[random.random().uintLessThan(usize, x.len)] = random.random().int(u8);
        _ = bl.parseVbt(&x);
    }
}

test "where the table is" {
    var r: [0x400]u8 = @splat(0);
    try expect(bl.vbtPlace(&r, 0x9000_0000) == null);
    @memcpy(r[0..16], "IntelGraphicsMem");
    try expectEqual(@as(u64, 0x9000_0400), bl.vbtPlace(&r, 0x9000_0000).?[0]);
    r[0x58] = 5;
    r[23] = 2;
    std.mem.writeInt(u64, r[0x3BA..0x3C2], 0x2000, .little);
    std.mem.writeInt(u32, r[0x3C2..0x3C6], 0x2200, .little);
    try expectEqual(@as(u64, 0x2000), bl.vbtPlace(&r, 0x9000_0000).?[0]);
    r[22] = 1;
    try expectEqual(@as(u64, 0x9000_2000), bl.vbtPlace(&r, 0x9000_0000).?[0]);
    try expectEqual(@as(u32, 0x2200), bl.vbtPlace(&r, 0x9000_0000).?[1]);
}
