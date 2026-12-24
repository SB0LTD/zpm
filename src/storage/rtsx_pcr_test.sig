const std = @import("std");
const rtsx = @import("rtsx_pcr.sig");
const sd = @import("sd_card.sig");
const Chip = @import("rtsx_pcr_fake.sig").Chip;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Reader = rtsx.Reader(Chip);
const Card = sd.Card(Reader);

var ram: [Chip.ram_bytes]u8 align(4096) = undefined;
var disk: [512 * 512]u8 = undefined;
var chip: Chip = undefined;
var reader: Reader = undefined;
var card: Card = undefined;

fn setup(c: Chip.Card) !void {
    @memset(&ram, 0xee);
    for (&disk, 0..) |*b, i| b.* = @truncate(i / 512 +% i *% 13);
    chip = .{ .ram = &ram, .disk = &disk, .card = c };
    chip.r(0xfe72).* = 2; // (pending bits clear by reading, as after reset)
    chip.r(0xfc00).* = 1;
    reader = .{ .io = &chip, .mem = chip.memory() };
    try reader.start(true);
    card = .{ .host = &reader };
    try clean();
}
fn clean() !void {
    if (chip.wrong) |w| {
        std.debug.print("chip: {s} ({x})\n", .{ w, chip.detail });
        return error.ChipMisused;
    }
}
/// Steps until the card settles, a millisecond apart.
fn settle() !void {
    for (0..20_000) |_| {
        if (card.step()) return clean();
        chip.delay(1000);
    }
    return error.NeverSettled;
}
fn inserted(c: Chip.Card) !void {
    try setup(c);
    chip.insert();
    try settle();
}

const sdsc = Chip.Card{ .high_capacity = false, .sectors = 3919872, .csd = .{ 0x002d0032, 0x135a83bc, 0xf6dbcf80, 0x16400000 } };

test "the clock generator's settings are the reference's" {
    // (worked out by hand from FreeBSD's rtsx_set_sd_clock)
    try expectEqual(rtsx.Clock{ .divide = 0x80, .n = 118, .div = 3, .depth = 1, .mcu = 7 }, rtsx.clockFor(250_000));
    try expectEqual(rtsx.Clock{ .divide = 0, .n = 98, .div = 2, .depth = 2, .mcu = 5 }, rtsx.clockFor(25_000_000));
    try expectEqual(rtsx.Clock{ .divide = 0, .n = 98, .div = 1, .depth = 3, .mcu = 4 }, rtsx.clockFor(50_000_000));
}

test "nothing in the slot: nothing happens, and the slot has no power" {
    try setup(.{});
    for (0..100) |_| try expect(!card.step());
    try expect(card.stage == .empty and chip.r(0xfd50).* & 3 == 3);
    try expectError(error.NoCard, card.read(0, disk[0..512]));
    try clean();
}

test "an SDHC card comes up wide, at 50 MHz, without a write" {
    try inserted(.{});
    try expect(card.ready());
    try expect(card.by_block and card.wide and card.high_speed and !card.read_only);
    try expectEqual(@as(u64, 15523840), card.sectors);
    try expectEqual(@as(u32, 50_000_000), chip.hz());
    try expect(chip.card.wide and chip.card.high_speed);
    try expectEqual(@as(u32, 0), chip.writes);
    var n: [5]u8 = undefined;
    try std.testing.expectEqualStrings("SC16G", card.name(&n));
    try std.testing.expectEqualStrings("SDHC", card.kind());
}

test "every step is short" {
    try setup(.{});
    chip.insert();
    var steps: u32 = 0;
    while (!card.ready()) : (steps += 1) {
        try expect(steps < 20_000);
        const t = chip.now;
        _ = card.step();
        try expect(chip.now - t < 20_000);
        chip.delay(1000);
    }
}

test "blocks: single, many, more than one transfer holds, and the last ones" {
    try inserted(.{});
    var buf: [96 * 1024]u8 = undefined;
    for ([_][2]usize{ .{ 0, 1 }, .{ 5, 2 }, .{ 9, 128 }, .{ 3, 129 }, .{ 100, 192 } }) |c| {
        @memset(&buf, 0);
        try card.read(c[0], buf[0 .. c[1] * 512]);
        try std.testing.expectEqualSlices(u8, disk[c[0] * 512 ..][0 .. c[1] * 512], buf[0 .. c[1] * 512]);
    }
    try card.read(card.sectors - 2, buf[0..1024]);
    try expectError(error.BadRequest, card.read(card.sectors - 1, buf[0..1024]));
    try expectError(error.BadRequest, card.read(std.math.maxInt(u64), buf[0..512]));
    try expectError(error.BadRequest, card.read(0, buf[0..100]));

    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
    for ([_][2]usize{ .{ 1, 1 }, .{ 20, 7 }, .{ 40, 129 } }) |c| {
        try card.write(c[0], buf[0 .. c[1] * 512]);
        try std.testing.expectEqualSlices(u8, buf[0 .. c[1] * 512], disk[c[0] * 512 ..][0 .. c[1] * 512]);
    }
    try expectEqual(@as(u32, 137), chip.writes);
    try expectEqual(@as(u32, 0), card.retries);
    try clean();
}

test "an old 2 GB card: byte addresses, no CMD8, no high speed" {
    var c = sdsc;
    c.version2 = false;
    c.switches = false;
    try inserted(c);
    try expect(card.ready() and !card.by_block and !card.high_speed and card.wide);
    try expectEqual(@as(u64, 3919872), card.sectors);
    try expectEqual(@as(u32, 25_000_000), chip.hz());
    var buf: [2048]u8 = undefined;
    try card.read(7, &buf);
    try std.testing.expectEqualSlices(u8, disk[7 * 512 ..][0..2048], &buf);
    try card.write(3, buf[0..512]);
    try std.testing.expectEqualSlices(u8, buf[0..512], disk[3 * 512 ..][0..512]);
    try clean();
}

test "damaged transfers are tried again, then at slower clocks" {
    try inserted(.{});
    var buf: [4096]u8 = undefined;
    chip.damage = 1;
    try card.read(8, &buf);
    try std.testing.expectEqualSlices(u8, disk[8 * 512 ..][0..4096], &buf);
    try expect(card.retries == 1 and card.clock_hz == 50_000_000);
    chip.max_good_hz = 25_000_000;
    try card.read(16, &buf);
    try std.testing.expectEqualSlices(u8, disk[16 * 512 ..][0..4096], &buf);
    try expectEqual(@as(u32, 25_000_000), chip.hz());
    chip.max_good_hz = 12_000_000;
    @memset(&buf, 0x5a);
    try card.write(16, &buf);
    try expectEqual(@as(u32, 10_000_000), chip.hz());
    try std.testing.expectEqualSlices(u8, &buf, disk[16 * 512 ..][0..4096]);
    chip.max_good_hz = 0;
    try expectError(error.Crc, card.read(16, &buf));
    try expectError(error.Crc, card.write(16, buf[0..512]));
    try clean();
}

test "a card that reads badly at high speed is started again without it" {
    try setup(.{});
    chip.max_good_hz = 25_000_000;
    chip.insert();
    try settle();
    try expect(card.ready() and !card.high_speed and chip.hz() == 25_000_000);
}

test "a write the card reports as failed is not called done" {
    try inserted(.{});
    var buf: [1024]u8 = @splat(0x11);
    chip.card.fail_writes = 1;
    try card.write(30, &buf);
    try expect(card.retries == 1);
    try std.testing.expectEqualSlices(u8, &buf, disk[30 * 512 ..][0..1024]);
    chip.card.fail_writes = 100;
    try expectError(error.Refused, card.write(30, &buf));
    try expectError(error.Refused, card.write(30, buf[0..512]));
    try clean();
}

test "write protection is kept" {
    try setup(.{});
    chip.write_protected = true;
    chip.insert();
    try settle();
    try expect(card.ready() and card.read_only);
    var buf: [512]u8 = @splat(0);
    try expectError(error.ReadOnly, card.write(0, &buf));
    try expectEqual(@as(u32, 0), chip.writes);
}

test "pulled out: in the middle of a read, noticed, and put back" {
    try inserted(.{});
    var buf: [65536]u8 = undefined;
    chip.leave_after = chip.transfers;
    try expectError(error.NoCard, card.read(0, &buf));
    try expect(card.step() and card.stage == .empty);
    try expect(chip.r(0xfd50).* & 3 == 3);
    chip.leave_after = null;
    chip.insert();
    try settle();
    try expect(card.ready());
    try card.read(0, &buf);
    try clean();
}

test "a card that comes and goes while it is brought up never gets stuck" {
    for (0..60) |n| {
        try setup(.{});
        chip.insert();
        for (0..200 + n * 2) |_| {
            _ = card.step();
            chip.delay(1000);
        }
        chip.eject();
        _ = card.step();
        try expect(card.stage == .empty);
        chip.insert();
        try settle();
        try expect(card.ready());
    }
}

test "cards that cannot be used say why" {
    try inserted(.{ .mmc = true });
    try expect(card.stage == .unusable and std.mem.startsWith(u8, card.why, "it does not answer as an SD card"));
    try expect(chip.r(0xfd50).* & 3 == 3);
    try inserted(.{ .locked = true });
    try expectEqual(.unusable, card.stage);
    try std.testing.expectEqualStrings("it is locked with a password", card.why);
    try inserted(.{ .csd = .{ 0xc00e0032, 0, 0, 0 } });
    try expectEqual(.unusable, card.stage);
    // A card that never leaves its start-up: three tries of two seconds each.
    try inserted(.{ .starts_after = 1_000_000 });
    try expect(card.stage == .unusable);
}

test "a chip that hangs or falls off the bus ends every wait" {
    try inserted(.{});
    var buf: [1024]u8 = undefined;
    chip.hang = true;
    const t = chip.now;
    try expectError(error.Timeout, card.read(0, &buf));
    try expect(chip.now - t < 3_000_000);
    try expect(card.stage == .unusable);
    try expectError(error.NoCard, card.read(0, &buf));
    try inserted(.{});
    chip.dead = true;
    try expectError(error.Gone, card.read(0, &buf));
    try expect(card.step() and card.stage == .empty);
    try setup(.{});
    chip.dead = true;
    try expectError(error.Gone, reader.start(false));
}

test "the maker's board settings: drive strength and a reversed socket" {
    try setup(.{});
    chip.vendor1 = 0;
    chip.vendor2 = 0x4000;
    try reader.start(false);
    try expect(chip.r(0xfd53).* == 0x01 and chip.r(0xfd5a).* == 0x13 and chip.r(0xff03).* & 0xb8 == 0xb8);
    chip.vendor1 = 1 << 24;
    try reader.start(false);
    try expect(chip.r(0xfd53).* == 0x41 and chip.r(0xfd5a).* == 0x96 and chip.r(0xff03).* & 0xb8 == 0x88);
    try clean();
}
