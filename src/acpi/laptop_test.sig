//! A whole laptop: tables written by hand in the shape of published ASUS and
//! HP ones, on the simulated machine of fake.sig.

const std = @import("std");
const aml = @import("aml.sig");
const ec = @import("ec.sig");
const pm = @import("pm.sig");
const fake = @import("fake.sig");
const laptop = @import("laptop.sig");
const t = std.testing;
const dword = fake.dword;

var nodes: [1024]aml.Node = undefined;
var buckets: [512]u32 = undefined;
var heap: [32768]u8 align(16) = undefined;
var slots: [40 * aml.SLOTS_PER_CALL]aml.Value = undefined;
var m: fake.Machine = undefined;
var l: laptop.Laptop = undefined;
pub var dsdt: fake.Asm = undefined;
var fadt: [276]u8 = undefined;

/// Where the simulated controller keeps things (its own choice).
pub const at = struct {
    pub const present = 0x10;
    pub const unit = 0x11;
    pub const state = 0x12;
    pub const plugged = 0x13;
    pub const lid = 0x14;
    pub const hotkey = 0x15;
    pub const light = 0x16;
    pub const design = 0x20;
    pub const full = 0x24;
    pub const rate = 0x28;
    pub const left = 0x2c;
    pub const volts = 0x30;
};

pub const Shape = struct {
    ec_sta: u8 = 0x0f,
    battery: bool = true,
    bix: bool = true,
    display: bool = false,
    asus: bool = true,
    /// What the _LID method does wrong: 1 / 0.
    broken_lid: bool = false,
    /// Its memory is shared with the firmware, under the global lock.
    shared: bool = false,
};

pub fn build(s: Shape) void {
    dsdt = fake.Asm.begin("DSDT", 2);
    const a = &dsdt;
    const sb = a.open(&.{0x10});
    a.put(.{"\\_SB_"});
    // The panel, as the graphics driver may have declared it.
    var d = a.open(&.{ 0x5b, 0x82 });
    a.put(.{"GFX0"});
    var f = a.method("_DOD", 0);
    a.end(f);
    var e = a.open(&.{ 0x5b, 0x82 });
    a.put(.{"DD1F"});
    a.end(e);
    a.end(d);
    d = a.open(&.{ 0x5b, 0x82 });
    a.put(.{"SLPB\x08_HID\x0c\x41\xd0\x0c\x0e"});
    a.end(d);

    const controller = a.open(&.{ 0x5b, 0x82 });
    a.put(.{ "EC0_\x08_HID\x0c\x41\xd0\x0c\x09", "\x08_STA\x0a", s.ec_sta });
    // IO (Decode16, 0x62, 0x62, 0, 1) IO (Decode16, 0x66, 0x66, 0, 1)
    a.put(.{"\x08_CRS\x11\x15\x0a\x12\x47\x01\x62\x00\x62\x00\x00\x01\x47\x01\x66\x00\x66\x00\x00\x01\x79\x00"});
    a.put(.{"\x08ECOK\x00"});
    f = a.method("_REG", 2);
    e = a.open(&.{0xa0});
    a.put(.{ 0x93, 0x68, 0x0a, 3, 0x70, 0x69, "ECOK" });
    a.end(e);
    a.end(f);
    a.put(.{"\x5b\x80ERAM\x03\x00\x0a\xff"});
    f = a.open(&.{ 0x5b, 0x81 });
    a.put(.{ "ERAM", @as(u8, if (s.shared) 0x11 else 0x01) });
    a.gap(at.present * 8);
    for ([_]*const [4]u8{ "BSTA", "UNIT", "STAT", "PLUG", "LIDO", "KEYC", "LITE" }) |n| a.unit(n, 8);
    a.gap((at.design - at.light - 1) * 8);
    for ([_]*const [4]u8{ "DCAP", "FCAP", "RATE", "RCAP", "VOLT" }) |n| a.unit(n, 32);
    a.end(f);

    if (s.battery) {
        const bat = a.open(&.{ 0x5b, 0x82 });
        a.put(.{"BAT0\x08_HID\x0c\x41\xd0\x0c\x0a"});
        a.put(.{ "\x08PINF\x12\x16\x14", "\x00" ** 20 });
        a.put(.{ "\x08PSTA\x12\x06\x04", "\x00" ** 4 });
        f = a.method("_STA", 0);
        a.put(.{ 0xa4, "BSTA" });
        a.end(f);
        const first: u8 = if (s.bix) 1 else 0;
        f = a.method(if (s.bix) "_BIX" else "_BIF", 0);
        for ([_]*const [4]u8{ "UNIT", "DCAP", "FCAP" }, 0..) |n, i| a.put(.{ 0x70, n, 0x88, "PINF", 0x0a, first + @as(u8, @intCast(i)), 0 });
        a.put(.{ 0xa4, "PINF" });
        a.end(f);
        f = a.method("_BST", 0);
        e = a.open(&.{0xa0}); // If (!ECOK) Return (Package (4) {})
        a.put(.{ 0x92, "ECOK", 0xa4, "\x12\x02\x04" });
        a.end(e);
        for ([_]*const [4]u8{ "STAT", "RATE", "RCAP", "VOLT" }, 0..) |n, i| a.put(.{ 0x70, n, 0x88, "PSTA", 0x0a, @as(u8, @intCast(i)), 0 });
        a.put(.{ 0xa4, "PSTA" });
        a.end(f);
        a.end(bat);
    }
    d = a.open(&.{ 0x5b, 0x82 });
    a.put(.{"AC0_\x08_HID\x0dACPI0003\x00"});
    f = a.method("_PSR", 0);
    a.put(.{ 0xa4, "PLUG" });
    a.end(f);
    a.end(d);
    d = a.open(&.{ 0x5b, 0x82 });
    a.put(.{"LID_\x08_HID\x0c\x41\xd0\x0c\x0d"});
    f = a.method("_LID", 0);
    if (s.broken_lid) a.put(.{ 0x78, 0x01, 0x00, 0, 0 });
    a.put(.{ 0xa4, "LIDO" });
    a.end(f);
    a.end(d);

    for ([_]struct { *const [4]u8, []const u8 }{
        .{ "_Q0A", "\x86SLPB\x0a\x80" },
        .{ "_Q80", "\x86LID_\x0a\x80" },
        .{ "_QA1", "\x86BAT0\x0a\x81" },
    }) |q| {
        if (!s.battery and q[0][2] == 'A') continue;
        f = a.method(q[0], 0);
        a.put(.{q[1]});
        a.end(f);
    }
    f = a.method("_QA0", 0);
    a.put(.{"\x86AC0_\x0a\x80"});
    a.end(f);
    if (s.asus) {
        f = a.method("_Q12", 0);
        a.put(.{"\x86ATKD\x0a\xff"});
        a.end(f);
    }
    for ([_]*const [4]u8{ "_Q0E", "_Q0F" }, [_]u8{ 0x87, 0x86 }) |q, v| {
        f = a.method(q, 0);
        if (s.display) a.put(.{ 0x86, "\x5e\x5e\x2eGFX0DD1F", 0x0a, v });
        a.end(f);
    }
    a.end(controller);

    if (s.asus) {
        d = a.open(&.{ 0x5b, 0x82 });
        a.put(.{"ATKD\x08_HID\x0c\x41\xd0\x0c\x14\x08ATKP\x00"});
        // Two blocks: method "NB", event 0xFF.
        a.put(.{ "\x08_WDG\x11\x2b\x0a\x28", "\xd0\x5e\x84\x97\x6d\x4e\xde\x11\x8a\x39\x08\x00\x20\x0c\x9a\x66" ++ "NB\x01\x02" });
        a.put(.{"\x35\xbb\x3c\x0b\xc2\xe3\xed\x45\x91\xc2\x4c\x5a\x6d\x19\x5d\x1c" ++ "\xff\x00\x01\x08"});
        f = a.method("WMNB", 3);
        a.put(.{ 0x8a, 0x6a, 0x00, "IIA0", 0x8a, 0x6a, 0x0a, 4, "IIA1" });
        e = a.open(&.{0xa0});
        a.put(.{ 0x93, 0x69, &dword(0x54494e49), 0x70, 0x01, "ATKP", 0xa4, 0x01 });
        a.end(e);
        e = a.open(&.{0xa0});
        a.put(.{ 0x93, 0x69, &dword(0x53545344), 0xa4, 0x7d, &dword(0x10000), "\x5e\x5e\x2eEC0_LITE", 0 });
        a.end(e);
        e = a.open(&.{0xa0});
        a.put(.{ 0x93, 0x69, &dword(0x53564544), 0x70, 0x7b, "IIA1", 0x0a, 0x7f, 0, "\x5e\x5e\x2eEC0_LITE", 0xa4, 0x01 });
        a.end(e);
        a.put(.{ 0xa4, &dword(0xfffffffe) });
        a.end(f);
        f = a.method("_WED", 1);
        a.put(.{ 0x70, "\x5e\x5e\x2eEC0_KEYC", 0x60, 0x70, 0x00, "\x5e\x5e\x2eEC0_KEYC" });
        e = a.open(&.{0xa0}); // (nothing before INIT, and nothing twice)
        a.put(.{ 0x91, 0x92, "ATKP", 0x92, 0x60, 0xa4, 0xff });
        a.end(e);
        a.put(.{ 0xa4, 0x60 });
        a.end(f);
        a.end(d);
    }
    a.end(sb);
}

fn put32(where: u8, v: u32) void {
    std.mem.writeInt(u32, m.ram[where..][0..4], v, .little);
}

/// A battery at 60 %, on battery, in mWh.
fn machine() void {
    m = .{};
    m.ram[at.present] = 0x1f;
    m.ram[at.state] = 1;
    m.ram[at.lid] = 1;
    m.ram[at.light] = 2;
    put32(at.design, 67_000);
    put32(at.full, 60_000);
    put32(at.rate, 12_000);
    put32(at.left, 36_000);
    put32(at.volts, 11_550);
}

fn begin(s: Shape, options: laptop.Options) !laptop.Outcome {
    build(s);
    fadt = fake.fadt();
    try l.init(m.system(), .{ .nodes = &nodes, .buckets = &buckets, .heap = &heap, .slots = &slots });
    const o = l.start(.{ .fadt = &fadt, .aml = &.{dsdt.table()} }, options);
    if (o == .running) _ = l.poll();
    try t.expectEqual(@as(u32, 0), m.errors);
    return o;
}

fn run(s: Shape) !void {
    try t.expectEqual(laptop.Outcome.running, try begin(s, .{}));
}

/// `us` of a machine polled every 20 ms.
fn pass(us: u64) void {
    const until = m.now + us;
    while (m.now < until) {
        m.now += 20_000;
        _ = l.poll();
    }
}

test "battery on battery power, in mW" {
    machine();
    try run(.{});
    try t.expectEqual(pm.Mode.switched, l.mode);
    try t.expectEqual(@as(usize, 0), l.vm.skipped);
    // 36 Wh of 60 Wh at 12 W: three hours.
    try t.expectEqual(laptop.Battery{ .percent = 60, .charging = false, .minutes_left = 180 }, l.state.battery.?);
    try t.expectEqual(false, l.state.ac.?);
    try t.expectEqual(false, l.state.lid_closed.?);
    try t.expect(m.logged("[battery] 60% on battery, 180 min left"));
}

test "battery through _BIF, in mA, and unknown values" {
    machine();
    m.ram[at.unit] = 1;
    put32(at.design, 5_800);
    put32(at.full, 5_000);
    put32(at.left, 1_250);
    put32(at.rate, 500);
    try run(.{ .bix = false });
    try t.expectEqual(laptop.Battery{ .percent = 25, .charging = false, .minutes_left = 150 }, l.state.battery.?);
    try t.expect(l.cells[0].amps);
    // An unknown rate: no time left is told, the level still is.
    put32(at.rate, 0xffff_ffff);
    put32(at.full, 0xffff_ffff); // the design capacity stands in
    m.raise(0xa1);
    pass(2_000_000);
    try t.expectEqual(laptop.Battery{ .percent = 22, .charging = false, .minutes_left = 0 }, l.state.battery.?);
    // No level at all: the last one stands for a while, then none is told.
    put32(at.left, 0xffff_ffff);
    pass(31_000_000);
    try t.expectEqual(@as(u8, 22), l.state.battery.?.percent);
    pass(120_000_000);
    try t.expect(l.state.battery == null);
}

test "charger and battery events, and readings no oftener than needed" {
    machine();
    try run(.{});
    var reads = m.ec_reads;
    pass(28_000_000);
    try t.expect(m.ec_reads - reads < 10); // (only the lid)
    // The charger goes in: told at once by _QA0.
    m.ram[at.plugged] = 1;
    m.ram[at.state] = 2;
    m.raise(0xa0);
    pass(1_100_000);
    try t.expectEqual(true, l.state.ac.?);
    try t.expectEqual(laptop.Battery{ .percent = 60, .charging = true, .minutes_left = 0 }, l.state.battery.?);
    // Without any event the level still moves, within 30 seconds.
    put32(at.left, 45_000);
    pass(31_000_000);
    try t.expectEqual(@as(u8, 75), l.state.battery.?.percent);
    // Held at 75 % by a charge limit: neither charging nor discharging, and
    // still on the charger.
    m.ram[at.state] = 0;
    pass(31_000_000);
    try t.expect(l.state.battery.?.charging);
    // The battery taken out.
    m.ram[at.present] = 0x0f;
    m.raise(0xa1);
    pass(1_100_000);
    try t.expect(l.state.battery == null);
    reads = m.ec_reads;
    // An event storm does not become a reading storm.
    m.ram[at.present] = 0x1f;
    for (0..50) |_| {
        m.raise(0xa1);
        pass(20_000);
    }
    try t.expect(m.ec_reads - reads < 100);
}

test "memory shared with the firmware: under the global lock, or not at all" {
    machine();
    try run(.{ .shared = true });
    try t.expect(m.lock_taken > 0 and !m.lock_held);
    try t.expectEqual(@as(u8, 60), l.state.battery.?.percent);
    m.refuse_lock = true;
    const reads = m.ec_reads;
    pass(31_000_000);
    try t.expectEqual(reads, m.ec_reads);
    try t.expectEqual(@as(u32, 0), m.errors);
}

test "two batteries, a weak charger, odd numbers" {
    const C = laptop.Cell;
    const S = laptop.summary;
    // 5 Ah at 10 V and 20 Wh: 25 + 5 of 50 + 20 Wh, 15 W: 2 hours.
    const two = [_]C{
        .{ .amps = true, .full = 5000, .remaining = 2500, .millivolts = 10_000, .state = 1, .rate = 1500 },
        .{ .full = 20_000, .remaining = 5_000, .state = 0, .rate = 0 },
    };
    try t.expectEqual(laptop.Battery{ .percent = 43, .charging = false, .minutes_left = 120 }, S(&two, false).?);
    // Plugged in and still losing: a charger while there is plenty left,
    // and none when the battery is about to be empty.
    var weak = C{ .full = 60_000, .remaining = 30_000, .state = 1, .rate = 5_000 };
    try t.expect(S(&.{weak}, true).?.charging);
    weak.remaining = 3_000;
    try t.expectEqual(laptop.Battery{ .percent = 5, .charging = false, .minutes_left = 36 }, S(&.{weak}, true).?);
    // More than full, a rate of nothing, no capacity.
    try t.expectEqual(@as(u8, 100), S(&.{.{ .full = 100, .remaining = 120 }}, null).?.percent);
    try t.expectEqual(@as(u32, 0), S(&.{.{ .full = 100, .remaining = 50, .state = 1, .rate = 0 }}, false).?.minutes_left);
    try t.expectEqual(@as(u32, 99 * 60), S(&.{.{ .full = 0xffff_fffe, .remaining = 0xffff_fffe, .state = 1, .rate = 1 }}, false).?.minutes_left);
    try t.expect(S(&.{.{ .full = 0, .remaining = 50 }}, false) == null);
    try t.expect(S(&.{}, true) == null);
}

test "the lid, by its event and by looking" {
    machine();
    try run(.{});
    try t.expectEqual(false, l.state.lid_closed.?);
    // No event yet: seen within 5 seconds.
    m.ram[at.lid] = 0;
    pass(5_200_000);
    try t.expectEqual(true, l.state.lid_closed.?);
    m.ram[at.lid] = 1;
    m.raise(0x80);
    pass(40_000);
    try t.expectEqual(false, l.state.lid_closed.?);
}

test "a lid that reads closed from the start is not believed until it says so" {
    machine();
    m.ram[at.lid] = 0;
    try run(.{});
    pass(20_000_000);
    try t.expect(l.state.lid_closed == null);
    m.raise(0x80);
    pass(40_000);
    try t.expectEqual(true, l.state.lid_closed.?);
}

test "a lid that cannot be read is left alone" {
    machine();
    try run(.{ .broken_lid = true });
    pass(60_000_000);
    try t.expect(l.lid == null and l.state.lid_closed == null);
    try t.expect(m.logged("[aml] \\_SB.EC0.LID._LID failed: DivideByZero"));
    // The rest goes on.
    try t.expectEqual(@as(u8, 60), l.state.battery.?.percent);
}

fn hotkey(code: u8) []const laptop.Key {
    m.ram[at.hotkey] = code;
    m.raise(0x12);
    pass(40_000);
    return m.takeKeys();
}

test "ASUS hotkeys: Linux's asus-nb-wmi codes" {
    machine();
    try run(.{});
    const K = laptop.Key;
    for ([_]struct { u8, K }{
        .{ 0x1f, .brightness_up }, .{ 0x20, .brightness_down }, .{ 0x30, .volume_up }, .{ 0x31, .volume_down },
        .{ 0x32, .mute },          .{ 0x35, .lock },            .{ 0x40, .previous },  .{ 0x41, .next },
        .{ 0x45, .play },          .{ 0x6b, .touchpad },        .{ 0x7c, .mic_mute },
    }) |c| try t.expectEqualSlices(K, &.{c[1]}, hotkey(c[0]));
    // An unknown one is told in the log, once per press; none is not.
    try t.expectEqual(@as(usize, 0), hotkey(0x99).len);
    try t.expect(m.logged("ASUS event 0x99"));
    try t.expectEqual(@as(usize, 0), hotkey(0).len);
    try t.expect(!m.logged("ASUS event 0xffffffff"));
}

test "keyboard light: up, down, round, and never past its ends" {
    machine();
    try run(.{});
    try t.expectEqual(@as(?u8, 2), l.key_light);
    for ([_]struct { u8, u8 }{ .{ 0xc4, 3 }, .{ 0xc4, 3 }, .{ 0xc7, 0 }, .{ 0xc5, 0 }, .{ 0xc7, 1 } }) |c| {
        _ = hotkey(c[0]);
        try t.expectEqual(c[1], m.ram[at.light]);
    }
}

test "brightness keys, with and without a display in the tables' eyes" {
    for ([_]bool{ false, true }) |display| {
        machine();
        try run(.{ .display = display });
        m.raise(0x0e);
        m.raise(0x0f);
        pass(40_000);
        try t.expect(!m.logged("failed"));
        // (once each, whichever way they came)
        try t.expectEqualSlices(laptop.Key, &.{ .brightness_down, .brightness_up }, m.takeKeys());
    }
    // Another maker's _Q0E is not a brightness key.
    machine();
    try run(.{ .asus = false });
    m.raise(0x0e);
    pass(40_000);
    try t.expectEqual(@as(usize, 0), m.takeKeys().len);
}

test "the power button and the sleep key" {
    machine();
    m.pm_status = pm.PWRBTN; // from before: the press that started it
    try run(.{});
    try t.expectEqual(@as(usize, 0), m.takeKeys().len);
    m.pm_status = pm.PWRBTN | 0x8001;
    pass(100_000);
    try t.expectEqualSlices(laptop.Key, &.{.power}, m.takeKeys());
    try t.expectEqual(@as(u16, 0x8001), m.pm_status); // only its own bit cleared
    m.raise(0x0a);
    pass(40_000);
    try t.expectEqualSlices(laptop.Key, &.{.sleep}, m.takeKeys());
}

test "ACPI mode: every event masked, already on, refused, left alone" {
    machine();
    try run(.{});
    try t.expectEqual(@as(u16, 0), m.pm_enable);
    try t.expect(std.mem.allEqual(u8, &m.gpe_enable, 0));
    // On already: no SMI.
    machine();
    m.pm_control = 1;
    m.enable_after = 0;
    try run(.{});
    try t.expectEqual(pm.Mode.already, l.mode);
    // Never answered: 3 seconds, then battery and lid without events.
    machine();
    m.enable_after = 0;
    try run(.{});
    try t.expectEqual(pm.Mode.refused, l.mode);
    try t.expect(m.now < 4_000_000);
    try t.expectEqual(@as(u8, 60), l.state.battery.?.percent);
    m.pm_status = pm.PWRBTN;
    pass(100_000);
    try t.expectEqual(@as(usize, 0), m.takeKeys().len);
    // Asked to leave it: nothing is written.
    machine();
    try t.expectEqual(laptop.Outcome.running, try begin(.{}, .{ .keep_mode = true }));
    try t.expectEqual(@as(u16, 0x0321), m.pm_enable);
    try t.expectEqual(@as(u64, 0), m.enable_at);
}

test "a desktop is left as it was" {
    machine();
    m.ram[at.present] = 0;
    try t.expectEqual(laptop.Outcome.no_laptop, try begin(.{ .ec_sta = 0, .battery = false }, .{}));
    try t.expectEqual(@as(u16, 0x0321), m.pm_enable);
    try t.expectEqual(@as(u32, 0), m.ec_writes);
    try t.expectEqual(@as(u64, 0), m.enable_at);
}

test "a controller that stops answering costs little and hangs nothing" {
    machine();
    try run(.{});
    m.ec_dead = true;
    m.event_count = 1;
    m.events[0] = 0x80;
    const from = m.now;
    const slept = m.slept;
    pass(10_000_000);
    try t.expect(m.now - from < 25_000_000);
    try t.expect(m.slept - slept > 0);
    try t.expect(l.controller.failures > 0);
    // And comes back.
    m.ec_dead = false;
    m.command = 0;
    m.out = null;
    m.event_count = 0;
    pass(35_000_000);
    try t.expectEqual(@as(u8, 60), l.state.battery.?.percent);
}

test "the controller: reads, writes, queries, no answer" {
    machine();
    m.pm_control = 1;
    try l.init(m.system(), .{ .nodes = &nodes, .buckets = &buckets, .heap = &heap, .slots = &slots });
    const c = &l.controller;
    try t.expect(c.present());
    try c.write(0x40, 0xa5);
    try t.expectEqual(@as(u8, 0xa5), m.ram[0x40]);
    try t.expectEqual(@as(u8, 0xa5), try c.read(0x40));
    try t.expect(!c.eventWaiting());
    m.raise(0x33);
    m.raise(0x44);
    try t.expect(c.eventWaiting());
    try t.expectEqual(@as(?u8, 0x33), try c.query());
    try t.expectEqual(@as(?u8, 0x44), try c.query());
    try t.expectEqual(@as(?u8, null), try c.query()); // 0: none
    try t.expectEqual(@as(u32, 0), m.errors);
    m.ec_dead = true;
    try t.expectError(error.Io, c.read(0x40));
    m.has_ec = false;
    try t.expect(!c.present() and !c.eventWaiting());
}

test "ECDT and _CRS" {
    // An ECDT as the specification lays it out (5.2.15).
    var e: [80]u8 = @splat(0);
    @memcpy(e[0..4], "ECDT");
    e[36] = 1;
    e[37] = 8;
    std.mem.writeInt(u64, e[40..48], 0x966, .little);
    e[48] = 1;
    e[49] = 8;
    std.mem.writeInt(u64, e[52..60], 0x962, .little);
    e[64] = 0x6e;
    const path = "\\_SB.EC0\x00";
    @memcpy(e[65..][0..path.len], path);
    const len = 65 + path.len;
    std.mem.writeInt(u32, e[4..8], len, .little);
    const p = ec.parseEcdt(e[0..len]).?;
    try t.expectEqual(ec.Ports{ .data = 0x962, .command = 0x966 }, p.ports);
    try t.expectEqualStrings("\\_SB.EC0", p.path);
    try t.expect(ec.parseEcdt(e[0..60]) == null);
    try t.expect(ec.parseEcdt(&.{}) == null);
    try t.expectEqual(ec.Ports{ .data = 0x62, .command = 0x66 }, ec.portsOf("\x47\x01\x62\x00\x62\x00\x00\x01\x47\x01\x66\x00\x66\x00\x00\x01\x79\x00").?);
    try t.expect(ec.portsOf("\x47\x01\x62\x00\x62\x00\x00\x01\x79\x00") == null);
}

test "ports that belong to others are not written" {
    try t.expect(laptop.portAllowed(0xb2, 8, true));
    try t.expect(laptop.portAllowed(0x62, 8, true));
    try t.expect(!laptop.portAllowed(0x64, 8, true));
    try t.expect(laptop.portAllowed(0x64, 8, false));
    try t.expect(!laptop.portAllowed(0xcf8, 32, true));
    try t.expect(!laptop.portAllowed(0x1f, 16, true)); // reaches 0x20
    try t.expect(!laptop.portAllowed(0xffff, 16, false));
    try t.expect(!laptop.portAllowed(0x1_0000, 8, false));
}
