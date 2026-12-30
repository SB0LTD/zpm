//! The AHCI driver against the simulated controller (ahci_fake.sig).
const std = @import("std");
const t = std.testing;
const ahci = @import("ahci.sig");
const Chip = @import("ahci_fake.sig").Chip;
const Hba = ahci.Hba(Chip);

const DATA_PAGES = 64;
var ram: [ahci.Memory.pages(DATA_PAGES) * 4096]u8 align(4096) = undefined;
var kept: [2][2][2 * Chip.EDGE * 4096]u8 = undefined;
var out: [300 * 1024]u8 = undefined;
var in: [300 * 1024]u8 = undefined;
var chip: Chip = undefined;
var hba: Hba = undefined;

const SECOND = 1_000_000;

fn plug(n: usize, slot: usize, shift: u6) *Chip.Port {
    const p = &chip.ports[n];
    const size = @as(usize, 2 * Chip.EDGE) << shift;
    p.* = .{ .kind = .disk, .shift = shift, .cache = kept[slot][0][0..size], .medium = kept[slot][1][0..size] };
    for (p.cache, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 9));
    @memcpy(p.medium, p.cache);
    return p;
}
fn new(implemented: u32) void {
    @memset(&ram, 0xff);
    chip = .{ .ram = &ram, .implemented = implemented };
    hba = .{ .io = &chip, .mem = chip.memory(DATA_PAGES), .window = 0x2000 };
}
fn clean() !void {
    if (chip.wrong) |w| {
        std.debug.print("the controller says: {s} ({x})\n", .{ w, chip.detail });
        return error.TestUnexpectedResult;
    }
}
fn fill(seed: u8, b: []u8) void {
    for (b, 0..) |*x, i| x.* = @truncate(((i *% 167) >> 3) +% i +% seed);
}

test "a drive is taken over, named, read and written" {
    new(0b10);
    const p = plug(1, 0, 9);
    try hba.start(20 * SECOND);
    try t.expectEqual(1, hba.drive_count);
    const d = &hba.drives[0];
    try t.expectEqualStrings("SAMSUNG SSD PM851 mSATA 256GB", d.model());
    try t.expectEqualStrings("S1KRNYAF500123", d.serial());
    try t.expectEqualStrings("EXT0100Q", d.firmware());
    const disk = hba.disk(0);
    try t.expectEqualStrings("SATA SSD", disk.kind);
    try t.expectEqual(500118192, disk.blocks);
    try t.expectEqual(512, disk.block_bytes);
    try t.expectEqual(256 * 1024, disk.max_bytes);
    try t.expectEqual(0x46, p.mode); // UDMA 6
    try t.expectEqual(1, chip.hba_resets);
    for ([_]u32{ 1, 8, 9, 100, 512 }, 0..) |n, i| {
        const len = n * 512;
        fill(@truncate(i), in[1..][0..len]);
        try disk.write(3, in[1..][0..len]);
        try t.expectEqual(0x35, p.last_code);
        try t.expectEqual(n, p.last_count);
        try disk.read(3, out[i..][0..len]);
        try t.expectEqualSlices(u8, in[1..][0..len], out[i..][0..len]);
        try t.expectEqualSlices(u8, in[1..][0..len], p.cache[3 * 512 ..][0..len]);
    }
    try disk.read(0x1000_0005, out[0..8192]); // (past 28 bits)
    for (out[0..8192], 0..) |b, i| try t.expectEqual(Chip.pattern(0x1000_0005 + i / 512, i % 512), b);
    try clean();
}

test "the last block, and nothing past it; 4 KiB blocks" {
    for ([_]u6{ 9, 12 }) |shift| {
        new(1);
        const p = plug(0, 0, shift);
        p.blocks = if (shift == 9) 0x3_a381_2ab0 else 976754646; // 8 TB, 4 TB
        try hba.start(20 * SECOND);
        const disk = hba.disk(0);
        const unit = disk.block_bytes;
        try t.expectEqual(@as(u32, 1) << @intCast(shift), unit);
        fill(5, in[0 .. 2 * unit]);
        try disk.write(disk.blocks - 2, in[0 .. 2 * unit]);
        try disk.read(disk.blocks - 1, out[0..unit]);
        try t.expectEqualSlices(u8, in[unit..][0..unit], out[0..unit]);
        const sent = p.commands;
        const d = &hba.drives[0];
        try t.expectError(error.Range, disk.read(disk.blocks, out[0..unit]));
        try t.expectError(error.BadRequest, hba.read(d, disk.blocks, out[0..unit]));
        try t.expectError(error.BadRequest, hba.write(d, disk.blocks - 1, in[0 .. 2 * unit]));
        try t.expectError(error.BadRequest, hba.write(d, 0, in[0 .. unit + 1]));
        try t.expectError(error.BadRequest, hba.read(d, 0, out[0 .. disk.max_bytes + unit]));
        try t.expectEqual(sent, p.commands);
        try clean();
    }
}

test "an old drive without 48-bit commands" {
    new(1);
    const p = plug(0, 0, 9);
    p.long = false;
    p.blocks = 0x0fff_ffff;
    p.rotating = true;
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    try t.expectEqualStrings("SATA disk", disk.kind);
    try t.expectEqual(128 * 1024, disk.max_bytes); // 256 blocks
    fill(2, in[0..disk.max_bytes]);
    try disk.write(0, in[0..disk.max_bytes]);
    try t.expectEqual(0xca, p.last_code);
    try t.expectEqual(0, p.last_count);
    try disk.read(0, out[0..disk.max_bytes]);
    try t.expectEqualSlices(u8, in[0..disk.max_bytes], out[0..disk.max_bytes]);
    try disk.write(disk.blocks - 1, in[0..512]);
    try disk.read(0x0abc_def0, out[0..512]);
    for (out[0..512], 0..) |b, i| try t.expectEqual(Chip.pattern(0x0abc_def0, i), b);
    try disk.flush();
    try t.expectEqual(0xe7, p.last_code);
    try clean();
}

test "what is not an internal disk is left alone" {
    new(0b111_1111);
    _ = plug(0, 0, 9);
    chip.ports[0].removable = true;
    chip.ports[1].kind = .optical;
    chip.ports[2].kind = .multiplier;
    _ = plug(3, 1, 9);
    chip.ports[3].external = true;
    _ = plug(5, 1, 9);
    chip.ports[5].locked = true;
    _ = plug(6, 1, 9);
    chip.np = 6;
    try hba.start(20 * SECOND);
    try t.expectEqual(1, hba.drive_count);
    try t.expectEqual(6, hba.drives[0].port);
    try t.expectEqual(1, hba.optical);
    try t.expectEqual(1, hba.external);
    try t.expectEqual(3, hba.refused);
    try hba.disk(0).read(1, out[0..512]);
    try t.expectEqualSlices(u8, chip.ports[6].medium[512..1024], out[0..512]);
    // Only the good one is still running.
    for (chip.ports[0..6]) |p| try t.expect(!p.cr and !p.fr);
    try clean();
}

test "all 32 ports are looked at" {
    new(0xffff_ffff);
    chip.np = 31;
    const p = plug(31, 0, 9);
    try hba.start(20 * SECOND);
    try t.expectEqual(1, hba.drive_count);
    try t.expectEqual(31, hba.drives[0].port);
    fill(6, in[0..4096]);
    try hba.disk(0).write(1, in[0..4096]);
    try t.expectEqualSlices(u8, in[0..4096], p.cache[512..][0..4096]);
    try hba.disk(0).read(1, out[0..4096]);
    try t.expectEqualSlices(u8, in[0..4096], out[0..4096]);
    try clean();
}

test "two drives do not mix" {
    new(0b101);
    _ = plug(0, 0, 9);
    const c = plug(2, 1, 12);
    c.serial = "other";
    c.link_after = 300_000;
    try hba.start(20 * SECOND);
    try t.expectEqual(2, hba.drive_count);
    fill(1, in[0..4096]);
    fill(2, in[4096..8192]);
    try hba.disk(0).write(9, in[0..4096]);
    try hba.disk(1).write(9, in[4096..8192]);
    try hba.disk(0).read(9, out[0..4096]);
    try t.expectEqualSlices(u8, in[0..4096], out[0..4096]);
    try hba.disk(1).read(9, out[0..4096]);
    try t.expectEqualSlices(u8, in[4096..8192], out[0..4096]);
    try t.expectEqualStrings("other", hba.disk(1).serial);
    try clean();
}

test "the firmware hands it over: quickly, busy, and never" {
    const cases = [_]struct { after: u64, busy: bool, never: bool, least: u64, most: u64 }{
        .{ .after = 5_000, .busy = false, .never = false, .least = 5_000, .most = 1_300_000 },
        .{ .after = 1_500_000, .busy = true, .never = false, .least = 1_500_000, .most = 2_800_000 },
        .{ .after = 0, .busy = false, .never = true, .least = 25_000, .most = 1_300_000 },
        .{ .after = 0, .busy = true, .never = true, .least = 2_000_000, .most = 3_300_000 },
    };
    for (cases) |x| {
        new(1);
        _ = plug(0, 0, 9);
        chip.has_handoff = true;
        chip.bohc = 1;
        chip.bios_after = x.after;
        chip.bios_busy = x.busy;
        chip.bios_never = x.never;
        const from = chip.now;
        try hba.start(20 * SECOND);
        try t.expectEqual(1, hba.drive_count);
        try t.expect(chip.now - from >= x.least and chip.now - from < x.most);
        try t.expect(chip.bohc & 2 != 0);
        try clean();
    }
}

test "controllers: staggered spin-up, 32-bit addresses, a forgotten port list, the firmware's engines running" {
    new(1);
    _ = plug(0, 0, 9);
    chip.staggered = true;
    chip.wide = false;
    chip.forgets_ports = true;
    chip.version = 0x0001_0000;
    try hba.start(20 * SECOND);
    try hba.disk(0).read(0, out[0..512]);
    try clean();
    new(1);
    const p = plug(0, 0, 9);
    chip.ghc = 1 << 31;
    p.cmd = 0x13;
    p.cr = true;
    p.fr = true;
    p.det = 3;
    p.busy = 0x50;
    p.clb = 0x7000_0000;
    p.fb = 0x7000_0400;
    try hba.start(20 * SECOND);
    try hba.disk(0).read(0, out[0..512]);
    try clean();
    // Memory above 4 GiB cannot be reached by it: refused before anything.
    new(1);
    chip.wide = false;
    hba.mem.bus +%= 1 << 32;
    try t.expectError(error.BadRequest, hba.start(20 * SECOND));
    try t.expectEqual(0, chip.hba_resets);
}

test "a slow disk is waited for, one that never gets ready is not" {
    new(0b11);
    const p = plug(0, 0, 9);
    p.rotating = true;
    p.spin_after = 9 * SECOND;
    try hba.start(20 * SECOND);
    try t.expectEqual(1, hba.drive_count);
    try clean();
    new(0b1);
    chip.ports[0].kind = .silent;
    var from = chip.now;
    try hba.start(20 * SECOND);
    try t.expectEqual(0, hba.drive_count);
    try t.expect(chip.now - from < 23 * SECOND);
    try clean();
    // Nothing plugged in anywhere: a good half second.
    new(0b1111);
    from = chip.now;
    try hba.start(20 * SECOND);
    try t.expectEqual(0, hba.drive_count);
    try t.expect(chip.now - from < 700_000);
    try clean();
}

test "a controller that hangs in its reset, or is gone" {
    new(1);
    _ = plug(0, 0, 9);
    chip.reset_hangs = true;
    const from = chip.now;
    try t.expectError(error.Timeout, hba.start(20 * SECOND));
    try t.expect(chip.now - from >= 1 * SECOND and chip.now - from < 2 * SECOND);
    try t.expect(chip.dma_stopped);
    new(1);
    chip.dead = true;
    try t.expectError(error.Gone, hba.start(20 * SECOND));
    new(1);
    const p = plug(0, 0, 9);
    _ = p;
    try hba.start(20 * SECOND);
    chip.dead = true;
    try t.expectError(error.Timeout, hba.disk(0).read(0, out[0..512]));
    try t.expect(chip.dma_stopped);
}

test "a read error is tried twice, an unknown command once" {
    new(1);
    const p = plug(0, 0, 9);
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    p.fail = .{ .code = 0x25, .err = 0x40, .times = 10 }; // UNC
    try t.expectError(error.Device, disk.read(0, out[0..512]));
    try t.expectEqual(8, p.fail.times);
    try t.expectEqual(0x4051, hba.last_tfd);
    p.fail = .{ .code = 0x25, .err = 0x04, .times = 10 }; // ABRT
    try t.expectError(error.Device, disk.read(0, out[0..512]));
    try t.expectEqual(9, p.fail.times);
    // DF without ERR never raises an error interrupt.
    p.fail = .{ .code = 0x35, .err = 0, .status = 0x70, .times = 10 };
    try t.expectError(error.Device, disk.write(0, in[0..512]));
    p.fail = .{ .code = 0x25, .err = 0x40, .times = 1 };
    try disk.read(0, out[0..512]);
    try t.expectEqualSlices(u8, p.cache[0..512], out[0..512]);
    // Fewer bytes than asked for are not a success.
    p.short = 1;
    try disk.read(1, out[0..512]);
    try t.expectEqualSlices(u8, p.cache[512..1024], out[0..512]);
    p.short = 100;
    try t.expectError(error.Device, disk.read(0, out[0..512]));
    try clean();
}

test "link errors: a port reset, and three more tries" {
    new(1);
    const p = plug(0, 0, 9);
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    const before = p.resets;
    p.link_errors = 3;
    fill(3, in[0..4096]);
    try disk.write(4, in[0..4096]);
    try t.expectEqual(before + 3, p.resets); // (it was left busy)
    try t.expectEqualSlices(u8, in[0..4096], p.cache[4 * 512 ..][0..4096]);
    p.link_errors = 40;
    const wrote = p.writes;
    try t.expectError(error.Device, disk.write(4, in[0..4096]));
    try t.expectError(error.Device, disk.write(4, in[0..4096]));
    p.link_errors = 0;
    try t.expectEqual(wrote, p.writes);
    try disk.read(4, out[0..4096]); // (and it still works after that)
    try clean();
    // It was unplugged and came back.
    p.serr |= 1 << 26;
    const seen = p.resets;
    try disk.read(4, out[0..4096]);
    try t.expectEqual(seen + 1, p.resets);
    try clean();
}

test "a command that is not answered: a port reset, once more, then given up on" {
    new(0b11);
    const p = plug(0, 0, 9);
    const other = plug(1, 1, 9);
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    p.swallow = 1;
    p.stuck = true;
    try disk.read(0, out[0..512]);
    try t.expectEqualSlices(u8, p.cache[0..512], out[0..512]);
    try clean();
    p.swallow = 100;
    var from = chip.now;
    try t.expectError(error.Timeout, disk.read(0, out[0..512]));
    // (15 s for the read, 10 for asking who it is: not sent a second time)
    try t.expect(chip.now - from >= 25 * SECOND and chip.now - from < 30 * SECOND);
    try t.expect(p.last_code == 0xec);
    try t.expect(!p.cr and !p.fr);
    from = chip.now;
    try t.expectError(error.Timeout, disk.write(0, in[0..512]));
    try t.expect(chip.now - from < 1000);
    // Its neighbour goes on.
    try hba.disk(1).read(0, out[0..512]);
    try t.expectEqualSlices(u8, other.cache[0..512], out[0..512]);
    try clean();
    // One that does not come back from its reset.
    new(1);
    const q = plug(0, 0, 9);
    try hba.start(20 * SECOND);
    q.swallow = 1;
    q.lost = true;
    from = chip.now;
    try t.expectError(error.Timeout, hba.disk(0).read(0, out[0..512]));
    try t.expect(chip.now - from < 25 * SECOND);
    try clean();
}

test "the cache, shutdown, sleep and a power cut" {
    new(1);
    const p = plug(0, 0, 9);
    try t.expect(hba.shutdown(SECOND, true)); // (never started: left alone)
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    fill(7, in[0..1024]);
    try disk.write(0, in[0..512]);
    try disk.flush();
    try t.expectEqual(0xea, p.last_code);
    try disk.write(1, in[512..1024]);
    chip.powerCut();
    try disk.read(0, out[0..1024]); // (started again)
    try t.expectEqualSlices(u8, in[0..512], out[0..512]);
    try t.expect(!std.mem.eql(u8, in[512..1024], out[512..1024]));
    try t.expectError(error.Device, disk.flush()); // (and says so)
    try clean();
    // Shut down for good: flushed, parked, its engines off.
    try disk.write(1, in[512..1024]);
    try t.expect(hba.shutdown(20 * SECOND, true));
    try t.expectEqual(1, p.parks);
    try t.expect(!p.cr and !p.fr);
    chip.powerCut();
    try disk.read(0, out[0..1024]);
    try t.expectEqualSlices(u8, in[0..1024], out[0..1024]);
    // For a restart: flushed, not parked.
    const flushed = p.flushes;
    try t.expect(hba.shutdown(20 * SECOND, false));
    try t.expectEqual(1, p.parks);
    try t.expectEqual(flushed + 1, p.flushes);
    try disk.flush(); // (nothing to do)
    try t.expectEqual(flushed + 1, p.flushes);
    try clean();
    // Its power went before the shutdown: nothing to wait for.
    try disk.read(0, out[0..512]);
    chip.powerCut();
    const from = chip.now;
    _ = hba.shutdown(20 * SECOND, true);
    try t.expect(chip.now - from < 1000);
    try disk.read(0, out[0..512]);
    try clean();
    // Another drive in its place afterwards is not written.
    chip.powerCut();
    p.serial = "S1KRNYAF500999";
    const wrote = p.writes;
    try t.expectError(error.Timeout, disk.write(0, in[0..512]));
    try t.expectEqual(wrote, p.writes);
}

/// Another drive (or the same) is put in the port.
fn swap(p: *Chip.Port, serial: []const u8) void {
    p.serial = serial;
    @memset(p.medium, 0xee);
    chip.replug(p);
}
fn untouched(p: *Chip.Port) !void {
    for (p.medium, p.cache) |a, b| try t.expect(a == 0xee and b == 0xee);
}

test "another drive in the bay is never written: swapped while idle, during a command, while shut down" {
    for (0..5) |how| {
        new(1);
        const p = plug(0, 0, 9);
        try hba.start(20 * SECOND);
        const disk = hba.disk(0);
        const d = &hba.drives[0];
        fill(3, in[0..4096]);
        switch (how) {
            0 => {},
            1 => { // the first try is not answered: a port reset finds it
                p.swallow = 1;
                chip.swap_on_swallow = "ANOTHER-DRIVE";
            },
            2 => _ = hba.shutdown(20 * SECOND, true),
            3 => { // only that the link was away is seen
                swap(p, "ANOTHER-DRIVE");
                p.serr = 1 << 16;
            },
            else => p.blocks = 1000, // (the same names, another size)
        }
        if (how != 1 and how != 3) swap(p, if (how == 4) p.serial else "ANOTHER-DRIVE");
        try t.expectError(error.Timeout, disk.write(4, in[0..4096]));
        try t.expect(d.state == .dead);
        try t.expectEqualStrings("another drive in its place", hba.why);
        try t.expectEqual(0, p.writes);
        try untouched(p);
        // And never again, whatever comes back.
        const sent = p.commands;
        try t.expectError(error.Timeout, disk.write(4, in[0..4096]));
        try t.expectError(error.Timeout, disk.flush());
        try t.expectEqual(sent, p.commands);
        try clean();
    }
}

test "the same drive out and in again goes on, with the data that was asked for" {
    new(1);
    const p = plug(0, 0, 9);
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    chip.replug(p);
    fill(9, in[0..4096]);
    try disk.write(4, in[0..4096]);
    try t.expectEqualSlices(u8, in[0..4096], p.cache[4 * 512 ..][0..4096]);
    // A retry after a reset and an IDENTIFY still has its own data.
    p.swallow = 1;
    fill(10, in[0..4096]);
    try disk.write(40, in[0..4096]);
    try t.expectEqualSlices(u8, in[0..4096], p.cache[40 * 512 ..][0..4096]);
    try hba.reidentify(&hba.drives[0]);
    try t.expectEqual(0xec, p.last_code);
    try disk.flush();
    swap(p, "ANOTHER-DRIVE");
    try t.expectError(error.Changed, hba.reidentify(&hba.drives[0]));
    try untouched(p);
    try clean();
}

test "a flush after a failed one, a failed shutdown or a lost cache is never a silent success" {
    new(1);
    const p = plug(0, 0, 9);
    try hba.start(20 * SECOND);
    const disk = hba.disk(0);
    fill(5, in[0..512]);
    try disk.write(1, in[0..512]);
    p.fail = .{ .code = 0xea, .err = 0x04, .times = 1 };
    try t.expectError(error.Device, disk.flush());
    try t.expectEqual(0, p.flushes);
    try disk.flush();
    try t.expectEqual(1, p.flushes);
    // A shutdown whose flush fails: the next flush starts it again and asks.
    try disk.write(2, in[0..512]);
    p.fail = .{ .code = 0xea, .err = 0x40, .times = 1 };
    try t.expect(!hba.shutdown(20 * SECOND, false));
    try t.expect(!hba.shutdown(20 * SECOND, false));
    try t.expectEqual(1, p.flushes);
    try disk.flush();
    try t.expectEqual(2, p.flushes);
    try t.expectEqualSlices(u8, in[0..512], p.medium[2 * 512 ..][0..512]);
    // Its power or its link went with the data: said once.
    for (0..4) |how| {
        try disk.write(3, in[0..512]);
        switch (how) {
            0 => chip.powerCut(),
            1 => chip.replug(p),
            2 => {
                chip.replug(p);
                try t.expect(!hba.shutdown(20 * SECOND, false));
            },
            else => {
                p.fail = .{ .code = 0xea, .err = 0x40, .times = 1 };
                try t.expect(!hba.shutdown(20 * SECOND, false));
                chip.powerCut();
            },
        }
        try disk.read(3, out[0..512]);
        try t.expectError(error.Device, disk.flush());
        try disk.flush();
    }
    // After a shutdown that went well a power cut loses nothing.
    try disk.write(3, in[0..512]);
    try t.expect(hba.shutdown(20 * SECOND, false));
    chip.powerCut();
    try disk.flush();
    try disk.write(3, in[0..512]);
    try disk.flush();
    try clean();
}

test "a shutdown is bounded" {
    new(1);
    const p = plug(0, 0, 9);
    try hba.start(20 * SECOND);
    p.swallow = 100;
    p.stuck = true;
    const from = chip.now;
    try t.expect(!hba.shutdown(3 * SECOND, true));
    try t.expect(chip.now - from < 4 * SECOND);
}

test "NVMe drives the firmware's RAID setting hides are counted" {
    new(1);
    _ = plug(0, 0, 9);
    chip.remap = 0b011;
    hba.window = 0x8_0000;
    try hba.start(20 * SECOND);
    try t.expectEqual(2, hba.hidden_nvme);
    try t.expectEqual(1, hba.drive_count);
    try clean();
}

test "IDENTIFY words that do not make a disk" {
    var page: [512]u8 = @splat(0);
    try t.expectError(error.Old, ahci.parse(&page));
    std.mem.writeInt(u16, page[98..100], 0x0300, .little);
    try t.expectError(error.Empty, ahci.parse(&page));
    std.mem.writeInt(u16, page[120..122], 1000, .little);
    try t.expectEqual(1000, (try ahci.parse(&page)).blocks);
    std.mem.writeInt(u16, page[212..214], 0x5000, .little);
    std.mem.writeInt(u16, page[234..236], 260, .little); // 520-byte blocks
    try t.expectError(error.BlockSize, ahci.parse(&page));
    std.mem.writeInt(u16, page[0..2], 0x848a, .little); // CompactFlash
    try t.expectError(error.NotADisk, ahci.parse(&page));
}
