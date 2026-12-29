//! The NVMe driver against the simulated drive (nvme_fake.sig).
const std = @import("std");
const t = std.testing;
const nvme = @import("nvme.sig");
const Drive = @import("nvme_fake.sig").Drive;
const Controller = nvme.Controller(Drive);

const DATA_PAGES = 64;
var ram: [nvme.Memory.pages(DATA_PAGES) * 4096]u8 align(4096) = undefined;
var kept: [2][2][2 * Drive.EDGE * 4096]u8 = undefined;
var out: [300 * 1024]u8 = undefined;
var in: [300 * 1024]u8 = undefined;

const SIZE_512: u64 = 1000215216; // a 512 GB drive
const SIZE_4K: u64 = 125026902;

fn space(slot: usize, blocks: u64, shift: u6) Drive.Space {
    const n = @as(usize, 2 * Drive.EDGE) << shift;
    const c = kept[slot][0][0..n];
    const m = kept[slot][1][0..n];
    for (c, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 9));
    @memcpy(m, c);
    return .{ .blocks = blocks, .shift = shift, .cache = c, .medium = m };
}

fn drive(shift: u6) Drive {
    @memset(&ram, 0xff); // (whatever was there before)
    var d = Drive{ .ram = &ram };
    d.spaces[0] = space(0, if (shift == 9) SIZE_512 else SIZE_4K, shift);
    return d;
}
fn controller(d: *Drive) Controller {
    return .{ .io = d, .mem = d.memory(DATA_PAGES), .window = 0x4000 };
}
fn clean(d: *Drive) !void {
    if (d.wrong) |w| {
        std.debug.print("the drive says: {s} ({x})\n", .{ w, d.detail });
        return error.TestUnexpectedResult;
    }
}
fn fill(seed: u8, b: []u8) void {
    for (b, 0..) |*x, i| x.* = @truncate(((i *% 167) >> 3) +% i +% seed);
}

test "a drive is started, named, read and written" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqualStrings("WDC PC SN530 SDBPNPZ-512G-1002", c.model());
    try t.expectEqualStrings("21091A800123", c.serial());
    try t.expectEqualStrings("2106", c.firmware());
    try t.expectEqual(1, c.space_count);
    const disk = c.disk(0);
    try t.expectEqual(SIZE_512, disk.blocks);
    try t.expectEqual(512, disk.block_bytes);
    try t.expectEqual(128 * 1024, disk.max_bytes); // MDTS 5
    try t.expectEqual(512110190592, disk.bytes());
    try disk.read(0, out[0..512]);
    try t.expectEqualSlices(u8, d.spaces[0].medium[0..512], out[0..512]);
    fill(3, in[0..512]);
    try disk.write(0, in[0..512]);
    try disk.read(0, out[0..512]);
    try t.expectEqualSlices(u8, in[0..512], out[0..512]);
    try clean(&d);
}

test "every length up to the most, across pages, from any address" {
    for ([_]u6{ 9, 12 }) |shift| {
        var d = drive(shift);
        var c = controller(&d);
        try c.start(20_000_000);
        const disk = c.disk(0);
        const unit = disk.block_bytes;
        // (one page, two pages by PRP 2, three and more by a list)
        const counts = if (shift == 9) [_]u32{ 1, 7, 8, 9, 15, 16, 17, 24, 25, 100, 118 } else [_]u32{ 1, 2, 3, 4, 5, 16, 31, 32, 1, 2, 3 };
        for (counts, 0..) |n, i| {
            const len = n * unit;
            const from = 1 + i * 3; // (an odd address in the caller's memory)
            fill(@truncate(i), in[from..][0..len]);
            try disk.write(5, in[from..][0..len]);
            try t.expectEqual(n, d.last_blocks);
            try disk.read(5, out[i..][0..len]);
            try t.expectEqualSlices(u8, in[from..][0..len], out[i..][0..len]);
            try t.expectEqualSlices(u8, in[from..][0..len], d.spaces[0].cache[5 * unit ..][0..len]);
        }
        const middle: u64 = if (shift == 9) 0x2fff_fff0 else 0x700_0001;
        const most = disk.max_bytes;
        try disk.read(middle, out[0..most]);
        for (out[0..most], 0..) |b, i| try t.expectEqual(Drive.pattern(middle + i / unit, i % unit), b);
        try clean(&d);
    }
}

test "the last block, and nothing past it" {
    for ([_]u6{ 9, 12 }) |shift| {
        var d = drive(shift);
        var c = controller(&d);
        try c.start(20_000_000);
        const disk = c.disk(0);
        const unit = disk.block_bytes;
        fill(9, in[0 .. 3 * unit]);
        try disk.write(disk.blocks - 3, in[0 .. 3 * unit]);
        try disk.read(disk.blocks - 1, out[0..unit]);
        try t.expectEqualSlices(u8, in[2 * unit ..][0..unit], out[0..unit]);
        const sent = d.commands;
        const s = &c.spaces[0];
        try t.expectError(error.Range, disk.read(disk.blocks, out[0..unit]));
        try t.expectError(error.Range, disk.write(disk.blocks - 1, in[0 .. 2 * unit]));
        try t.expectError(error.Range, disk.read(0, out[0 .. unit - 1]));
        try t.expectError(error.Range, disk.read(0, out[0..0]));
        try t.expectError(error.Range, disk.read(0, out[0 .. disk.max_bytes + unit]));
        // (and the driver itself, asked without block.sig's check)
        try t.expectError(error.BadRequest, c.read(s, disk.blocks, out[0..unit]));
        try t.expectError(error.BadRequest, c.write(s, disk.blocks - 1, in[0 .. 2 * unit]));
        try t.expectError(error.BadRequest, c.write(s, std.math.maxInt(u64), in[0..unit]));
        try t.expectError(error.BadRequest, c.read(s, 0, out[0 .. unit + 1]));
        try t.expectEqual(sent, d.commands);
        try clean(&d);
    }
}

test "block numbers past 32 bits" {
    var d = drive(9);
    d.spaces[0].blocks = 15628053168; // 8 TB
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    fill(1, in[0..1024]);
    try disk.write(disk.blocks - 2, in[0..1024]);
    try disk.read(disk.blocks - 2, out[0..1024]);
    try t.expectEqualSlices(u8, in[0..1024], out[0..1024]);
    try disk.read(0x1_0000_0005, out[0..512]);
    for (out[0..512], 0..) |b, i| try t.expectEqual(Drive.pattern(0x1_0000_0005, i), b);
    try clean(&d);
}

test "MDTS: none, small, and larger than the buffer" {
    for ([_][2]u32{ .{ 0, 256 * 1024 }, .{ 1, 8192 }, .{ 6, 256 * 1024 }, .{ 9, 256 * 1024 } }) |x| {
        var d = drive(12);
        d.mdts = @intCast(x[0]);
        var c = controller(&d);
        try c.start(20_000_000);
        try t.expectEqual(x[1], c.max_bytes);
        const disk = c.disk(0);
        fill(2, in[0..x[1]]);
        try disk.write(1, in[0..x[1]]);
        try disk.read(1, out[0..x[1]]);
        try t.expectEqualSlices(u8, in[0..x[1]], out[0..x[1]]);
        try clean(&d);
    }
}

test "the queues go round, at the smallest size too, and the doorbells may be apart" {
    for ([_]u16{ 1, 2, 15, 1023 }, [_]u4{ 0, 1, 3, 5 }) |mqes, stride| {
        var d = drive(9);
        d.mqes = mqes;
        d.dstrd = stride;
        var c = controller(&d);
        try c.start(20_000_000);
        const disk = c.disk(0);
        for (0..70) |i| {
            fill(@truncate(i), in[0..512]);
            try disk.write(i, in[0..512]);
            try disk.read(i, out[0..512]);
            try t.expectEqualSlices(u8, in[0..512], out[0..512]);
        }
        try clean(&d);
    }
    // (a stride whose doorbells are outside what is mapped)
    var d = drive(9);
    d.dstrd = 12;
    var c = controller(&d);
    try t.expectError(error.Unsupported, c.start(20_000_000));
}

test "the firmware's leavings: enabled, enabled and starting, shut down" {
    var d = drive(9);
    d.cc = 0x0046_0001;
    d.rdy = true;
    var c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqual(1, d.resets);
    try clean(&d);
    // Still coming up.
    d = drive(9);
    d.cc = 0x0046_0001;
    d.change_at = d.now + 700_000;
    c = controller(&d);
    try c.start(20_000_000);
    try clean(&d);
    // After its shutdown notification.
    d = drive(9);
    d.cc = 0x0046_4001;
    d.rdy = true;
    d.shst = 2;
    c = controller(&d);
    try c.start(20_000_000);
    try c.disk(0).read(0, out[0..512]);
    try clean(&d);
    // On its way down.
    d = drive(9);
    d.change_at = d.now + 400_000;
    d.rdy = true;
    c = controller(&d);
    try c.start(20_000_000);
    try clean(&d);
}

test "a controller that never gets ready, or never stops, takes a bounded time" {
    var d = drive(9);
    d.never_ready = true;
    var c = controller(&d);
    var from = d.now;
    try t.expectError(error.Timeout, c.start(20_000_000));
    try t.expect(d.now - from >= 2_000_000); // CAP.TO: 4 times 500 ms
    try t.expect(d.now - from < 8_000_000);
    try t.expectError(error.BadRequest, c.read(&c.spaces[0], 0, out[0..512])); // (no disk to read)

    // CAP.TO says two minutes: the caller's limit counts.
    d = drive(9);
    d.never_ready = true;
    d.to = 255;
    c = controller(&d);
    from = d.now;
    try t.expectError(error.Timeout, c.start(3_000_000));
    try t.expect(d.now - from < 9_000_000);

    // It does not let go of the firmware's queues: no memory for it.
    d = drive(9);
    d.cc = 0x0046_0001;
    d.rdy = true;
    d.never_stops = true;
    c = controller(&d);
    try t.expectError(error.Timeout, c.start(20_000_000));
    try t.expect(d.dma_stopped);

    // It says at once that it broke down.
    d = drive(9);
    d.fatal = true;
    d.never_ready = true;
    c = controller(&d);
    from = d.now;
    try t.expectError(error.Fatal, c.start(20_000_000));
    try t.expect(d.now - from < 1_000_000);

    d = drive(9);
    d.dead = true;
    c = controller(&d);
    try t.expectError(error.Gone, c.start(20_000_000));
}

test "controllers this driver does not do" {
    var d = drive(9);
    d.css = 0x80; // only the admin commands
    var c = controller(&d);
    try t.expectError(error.Unsupported, c.start(20_000_000));
    d = drive(9);
    d.mpsmin = 1;
    c = controller(&d);
    try t.expectError(error.Unsupported, c.start(20_000_000));
    d = drive(9);
    d.sqes = 0x77; // (128-byte commands)
    c = controller(&d);
    try t.expectError(error.Unsupported, c.start(20_000_000));
    d = drive(9);
    d.kind = 3; // an administrative controller
    c = controller(&d);
    try t.expectError(error.Unsupported, c.start(20_000_000));
    try t.expectEqualStrings("not a controller of drives", c.why);
}

test "formats: metadata and other block sizes are refused, others beside them are not" {
    var d = drive(9);
    d.spaces[0].metadata = 8;
    d.spaces[1] = space(1, 5000, 12);
    d.spaces[1].format = 2;
    var c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqual(1, c.space_count);
    try t.expectEqual(1, c.refused_spaces);
    try t.expectEqualStrings("formatted with metadata", c.why);
    const disk = c.disk(0);
    try t.expectEqual(5000, disk.blocks);
    try t.expectEqual(4096, disk.block_bytes);
    try disk.read(4999, out[0..4096]);
    try t.expectEqualSlices(u8, d.spaces[1].medium[255 * 4096 ..][0..4096], out[0..4096]);
    try clean(&d);
    d = drive(9);
    d.spaces[0].shift = 13;
    c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqual(0, c.space_count);
    try t.expectEqual(1, c.refused_spaces);
}

test "namespaces: two of them, one not attached, a controller from before the list" {
    var d = drive(9);
    d.spaces[1] = space(1, 777, 9);
    d.spaces[1].inactive = true;
    d.spaces[2] = space(1, 5000, 9);
    var c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqual(2, c.space_count);
    try t.expectEqual(3, c.spaces[1].id);
    fill(4, in[0..512]);
    try c.disk(1).write(7, in[0..512]);
    try t.expectEqualSlices(u8, in[0..512], d.spaces[2].cache[7 * 512 ..][0..512]);
    try clean(&d);
    d = drive(9);
    d.spaces[2] = space(1, 5000, 9);
    d.version = 0x0001_0000;
    c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqual(2, c.space_count);
    try clean(&d);
    d = drive(9);
    d.version = 0x0001_0300;
    d.list_unsupported = true;
    c = controller(&d);
    try c.start(20_000_000);
    try t.expectEqual(1, c.space_count);
    try clean(&d);
}

test "error statuses: what is tried again, and what each one becomes" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    // An unrecovered read error with Do Not Retry: once.
    d.refuse = .{ .opcode = 2, .status = 0x4000 | 0x281, .times = 100 };
    try t.expectError(error.Device, disk.read(0, out[0..512]));
    try t.expectEqual(99, d.refuse.times);
    try t.expectEqual(0x281, c.last_status & 0x7ff);
    try t.expectEqualStrings("unrecovered read error", nvme.statusText(c.last_status));
    // Without it: four times in all.
    d.refuse = .{ .opcode = 2, .status = 0x281, .times = 100 };
    try t.expectError(error.Device, disk.read(0, out[0..512]));
    try t.expectEqual(96, d.refuse.times);
    // It works the third time.
    d.refuse = .{ .opcode = 1, .status = 0x006, .times = 2 };
    fill(6, in[0..512]);
    try disk.write(3, in[0..512]);
    try t.expectEqualSlices(u8, in[0..512], d.spaces[0].cache[3 * 512 ..][0..512]);
    // Not ready yet: for as long as a command may take.
    d.refuse = .{ .opcode = 2, .status = 0x082, .times = 60 };
    try disk.read(3, out[0..512]);
    try t.expectEqualSlices(u8, in[0..512], out[0..512]);
    d.refuse = .{ .opcode = 2, .status = 0x082, .times = 1_000_000 };
    const from = d.now;
    try t.expectError(error.Device, disk.read(3, out[0..512]));
    try t.expect(d.now - from < 11_000_000);
    // Writes refused: two ways to say it, and a locked drive.
    d.refuse = .{ .opcode = 1, .status = 0x4000 | 0x182, .times = 1 };
    try t.expectError(error.ReadOnly, disk.write(0, in[0..512]));
    d.refuse = .{ .opcode = 1, .status = 0x4000 | 0x020, .times = 1 };
    try t.expectError(error.ReadOnly, disk.write(0, in[0..512]));
    d.refuse = .{ .opcode = 1, .status = 0x4000 | 0x286, .times = 1 };
    try t.expectError(error.Device, disk.write(0, in[0..512]));
    try t.expectEqual(0, d.resets); // (no error status resets anything)
    try disk.read(3, out[0..512]);
    try clean(&d);
}

test "a write-protected namespace takes no write" {
    var d = drive(9);
    d.spaces[0].protected = true;
    var c = controller(&d);
    try c.start(20_000_000);
    const sent = d.commands;
    try t.expectError(error.ReadOnly, c.disk(0).write(0, in[0..512]));
    try t.expectEqual(sent, d.commands);
    try c.disk(0).read(0, out[0..512]);
    try clean(&d);
}

test "a command that is not answered: a reset, once more, then given up on" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    fill(8, in[0..4096]);
    d.swallow = 1;
    try disk.write(8, in[0..4096]);
    try t.expectEqual(1, d.resets);
    try t.expectEqual(1, c.resets);
    try disk.read(8, out[0..4096]);
    try t.expectEqualSlices(u8, in[0..4096], out[0..4096]);
    try clean(&d);
    // Broken down (CSTS.CFS): seen at once, the same way.
    d.break_down = true;
    const quick = d.now;
    try disk.read(8, out[0..4096]);
    try t.expect(d.now - quick < 1_000_000);
    try t.expectEqual(2, d.resets);
    try clean(&d);
    // Never again.
    d.swallow = 1000;
    var from = d.now;
    try t.expectError(error.Timeout, disk.read(8, out[0..4096]));
    try t.expect(d.now - from >= 20_000_000 and d.now - from < 25_000_000);
    try t.expectEqual(0, d.cc & 1); // stopped: it reaches no memory
    from = d.now;
    const sent = d.commands;
    try t.expectError(error.Timeout, disk.write(8, in[0..512]));
    try t.expectError(error.Timeout, disk.flush());
    try t.expect(d.now - from < 1000);
    try t.expectEqual(sent, d.commands);
    try t.expect(!c.shutdown(1_000_000));
}

test "the drive falls off the bus in the middle" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    d.dead = true;
    const from = d.now;
    try t.expectError(error.Timeout, c.disk(0).read(0, out[0..512]));
    try t.expect(d.now - from < 100_000);
    try t.expect(d.dma_stopped);
}

test "admin commands that fail or hang end the start" {
    var d = drive(9);
    d.swallow_admin = 1000;
    var c = controller(&d);
    const from = d.now;
    try t.expectError(error.Timeout, c.start(60_000_000));
    try t.expect(d.now - from < 12_000_000);
    d = drive(9);
    d.refuse = .{ .opcode = 5, .io = false, .status = 0x4000 | 0x102, .times = 1 };
    c = controller(&d);
    try t.expectError(error.Refused, c.start(20_000_000));
    try t.expectEqual(5, c.last_opcode);
    // (the number of queues is only asked for politeness)
    d = drive(9);
    d.refuse = .{ .opcode = 9, .io = false, .status = 0x4000 | 0x002, .times = 1 };
    c = controller(&d);
    try c.start(20_000_000);
    try c.disk(0).read(0, out[0..512]);
    try clean(&d);
}

test "a stray completion is not taken for the command's" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    d.stray = true;
    d.refuse = .{ .opcode = 2, .status = 0x4000 | 0x281, .times = 1 };
    try t.expectError(error.Device, c.disk(0).read(0, out[0..512]));
    try c.disk(0).read(1, out[0..512]);
    try t.expectEqualSlices(u8, d.spaces[0].medium[512..][0..512], out[0..512]);
    try clean(&d);
}

test "the volatile cache: a flush keeps what a power cut would lose" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    fill(5, in[0..1024]);
    try disk.write(0, in[0..512]);
    try disk.flush();
    try t.expectEqual(1, d.flushes);
    try disk.write(1, in[512..1024]);
    d.powerCut();
    // (it lost its state with its power: started again by the next read)
    try disk.read(0, out[0..1024]);
    try t.expectEqualSlices(u8, in[0..512], out[0..512]);
    try t.expect(!std.mem.eql(u8, in[512..1024], out[512..1024]));
    try clean(&d);
    // A drive without one is not asked.
    d = drive(9);
    d.vwc = 0;
    c = controller(&d);
    try c.start(20_000_000);
    try c.disk(0).flush();
    try t.expectEqual(0, d.flushes);
    try clean(&d);
}

test "shutdown keeps the cache; the drive starts again when it is used" {
    var d = drive(9);
    var c = controller(&d);
    try t.expect(c.shutdown(1_000_000)); // (never started: left alone)
    try t.expectEqual(0, d.shutdowns);
    try c.start(20_000_000);
    const disk = c.disk(0);
    fill(7, in[0..512]);
    try disk.write(100, in[0..512]);
    try t.expect(c.shutdown(10_000_000));
    try t.expectEqual(2, d.shst);
    try t.expectEqual(1, d.shutdowns);
    try t.expect(c.shutdown(10_000_000)); // (once is enough)
    try disk.flush();
    try t.expectEqual(1, d.shutdowns);
    try clean(&d);
    // Asleep, its power kept.
    try disk.read(100, out[0..512]);
    try t.expectEqualSlices(u8, in[0..512], out[0..512]);
    try clean(&d);
    // Its power gone meanwhile.
    try t.expect(c.shutdown(10_000_000));
    d.powerCut();
    try disk.read(100, out[0..512]);
    try t.expectEqualSlices(u8, in[0..512], out[0..512]);
    try clean(&d);
}

test "a shutdown that does not end is not waited for beyond the limit" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    d.never_shuts_down = true;
    const from = d.now;
    try t.expect(!c.shutdown(3_000_000));
    try t.expect(d.now - from >= 2_900_000 and d.now - from < 3_100_000);
    // RTD3E is respected when the caller has the time.
    d = drive(9);
    d.rtd3e = 8_000_000;
    d.shutdown_after = 7_500_000;
    c = controller(&d);
    try c.start(20_000_000);
    try t.expect(c.shutdown(20_000_000));
    try clean(&d);
}

test "another drive after sleep is not written" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    try t.expect(c.shutdown(10_000_000));
    d.powerCut();
    d.serial = "21091A800999";
    try t.expectError(error.Timeout, disk.write(0, in[0..512]));
    try t.expectEqual(0, d.writes);
    // The same drive, formatted anew.
    d = drive(9);
    c = controller(&d);
    try c.start(20_000_000);
    try t.expect(c.shutdown(10_000_000));
    d.powerCut();
    d.spaces[0].blocks -= 1;
    try t.expectError(error.Timeout, disk.write(0, in[0..512]));
    try t.expectEqual(0, d.writes);
}

test "asked who it is while running" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    try c.reidentify();
    try disk.read(0, out[0..512]);
    try t.expect(c.shutdown(10_000_000));
    try c.reidentify(); // (awake again for it)
    try clean(&d);
    // Another drive, whether its controller was reset or not.
    for (0..2) |how| {
        d = drive(9);
        c = controller(&d);
        try c.start(20_000_000);
        d.serial = "21091A800999";
        if (how == 1) d.powerCut();
        try t.expectError(error.Changed, c.reidentify());
        try t.expectError(error.Timeout, disk.write(0, in[0..512]));
        try t.expectEqual(0, d.writes);
    }
    // Swapped under a command that was not answered.
    d = drive(9);
    c = controller(&d);
    try c.start(20_000_000);
    d.swallow = 1;
    d.serial = "21091A800999";
    try t.expectError(error.Timeout, disk.write(0, in[0..512]));
    try t.expectEqual(0, d.writes);
}

test "a flush after a failed one, a failed shutdown or a lost cache is never a silent success" {
    var d = drive(9);
    var c = controller(&d);
    try c.start(20_000_000);
    const disk = c.disk(0);
    fill(5, in[0..512]);
    try disk.write(1, in[0..512]);
    d.refuse = .{ .opcode = 0, .status = 0x4006, .times = 1 };
    try t.expectError(error.Device, disk.flush());
    try t.expectEqual(0, d.flushes);
    try disk.flush();
    try t.expectEqual(1, d.flushes);
    // A shutdown that did not end: the next flush starts it and asks.
    try disk.write(2, in[0..512]);
    d.never_shuts_down = true;
    try t.expect(!c.shutdown(3_000_000));
    try t.expect(!c.shutdown(3_000_000));
    d.never_shuts_down = false;
    try disk.flush();
    try t.expectEqual(2, d.flushes);
    try t.expectEqualSlices(u8, in[0..512], d.spaces[0].medium[2 * 512 ..][0..512]);
    // Its power went with the data: said once.
    for (0..3) |how| {
        try disk.write(3, in[0..512]);
        if (how == 1) {
            d.never_shuts_down = true;
            try t.expect(!c.shutdown(3_000_000));
            d.never_shuts_down = false;
        }
        d.powerCut();
        if (how == 2) try t.expect(!c.shutdown(3_000_000));
        try disk.read(3, out[0..512]);
        try t.expectError(error.Device, disk.flush());
        try disk.flush();
    }
    // After a shutdown that went well a power cut loses nothing.
    try disk.write(3, in[0..512]);
    try t.expect(c.shutdown(10_000_000));
    d.powerCut();
    try disk.flush();
    try disk.write(3, in[0..512]);
    try disk.flush();
    try clean(&d);
}

test "names are made fit to print" {
    var b: [40]u8 = undefined;
    try t.expectEqualStrings("A B?C", nvme.tidy(&b, "  A B\x1bC   "));
    try t.expectEqualStrings("", nvme.tidy(&b, " \x00\x00"));
}
