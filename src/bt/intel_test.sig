const std = @import("std");
const intel = @import("intel.sig");
const fake = @import("intel_fake.sig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

var file: [fake.FILE_SIZE]u8 = undefined;
var now: u64 = 0;

const Shelf = struct {
    sfi: ?[]const u8,
    ddc: ?[]const u8 = &fake.DDC,
    only: []const u8 = "intel/ibt-19-0-4",
    asked: [4][32]u8 = undefined,
    asked_len: [4]usize = undefined,
    n: usize = 0,

    fn find(ctx: *anyopaque, name: []const u8) ?[]const u8 {
        const s: *Shelf = @ptrCast(@alignCast(ctx));
        if (s.n < 4) {
            @memcpy(s.asked[s.n][0..name.len], name);
            s.asked_len[s.n] = name.len;
            s.n += 1;
        }
        if (!std.mem.eql(u8, name[0 .. name.len - 4], s.only)) return null;
        return if (std.mem.endsWith(u8, name, ".sfi")) s.sfi else s.ddc;
    }
    fn files(s: *Shelf) intel.Files {
        return .{ .ctx = s, .find = find };
    }
};

/// Run the loader against the chip until it ends.
fn run(l: *intel.Loader, chip: *fake.Chip) !void {
    var turns: usize = 0;
    while (!l.done()) : (turns += 1) {
        if (turns > 20_000) return error.NeverEnds;
        now += 1000;
        if (l.poll(now)) |o| switch (o.pipe) {
            .control => chip.control(o.data),
            .bulk => chip.bulk(o.data),
        } else now += 50_000;
        const n = chip.n;
        chip.n = 0;
        for (0..n) |i| l.event(chip.events[i][0..chip.lens[i]]);
        if (chip.wrong) |w| {
            std.debug.print("the chip refused: {s}\n", .{w});
            return error.Refused;
        }
    }
}

test "AX201: the bootloader takes the file and the firmware starts" {
    const f = fake.firmwareFile(&file, false);
    var chip = fake.Chip{ .file = f };
    var shelf = Shelf{ .sfi = f };
    var l = intel.Loader{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.state == .ready and l.loaded and l.why == null);
    try expectEqualStrings("intel/ibt-19-0-4.sfi", shelf.asked[0][0..shelf.asked_len[0]]);
    try expectEqualStrings("intel/ibt-19-0-4.ddc", shelf.asked[1][0..shelf.asked_len[1]]);
    try expect(chip.verified and !chip.bootloader and !chip.restarted);
    try std.testing.expectEqualSlices(u8, &fake.DDC, chip.ddc[0..chip.ddc_len]);
    try expectEqual(@as(u8, 2), l.ddc_records);
    try std.testing.expectEqualSlices(u8, &.{ 0x87, 0x0c, 0, 0, 0, 0, 0, 0 }, &chip.mask.?);
    try std.testing.expectEqualSlices(u8, &.{ 83, 7, 26 }, &l.version.build);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 }, &l.boot.address);
}

test "a newer chip: the TLV version, ECDSA and RSA headers" {
    for ([_]bool{ true, false }) |ecdsa| {
        const f = fake.firmwareFile(&file, true);
        var chip = fake.Chip{ .file = f, .tlv = true, .ecdsa = ecdsa };
        var shelf = Shelf{ .sfi = f, .only = "intel/ibt-0190-0141" };
        var l = intel.Loader{ .files = shelf.files() };
        try run(&l, &chip);
        // (0x01000900 is type 0x190 step 0, 0x01000410 type 0x141 step 0)
        try expectEqualStrings("intel/ibt-0190-0141.sfi", shelf.asked[0][0..shelf.asked_len[0]]);
        try expect(l.state == .ready and l.loaded and chip.verified);
    }
}

test "firmware already running: nothing is loaded" {
    var chip = fake.Chip{ .file = "", .bootloader = false };
    var shelf = Shelf{ .sfi = null };
    var l = intel.Loader{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.state == .ready and !l.loaded and shelf.n == 0 and chip.pieces == 0);
    try expect(chip.mask != null and l.version.hw_variant == 0x13 and !l.version.tlv);
}

test "a chip that does not answer is reset once, then given up" {
    const f = fake.firmwareFile(&file, false);
    var chip = fake.Chip{ .file = f, .asleep = true };
    var shelf = Shelf{ .sfi = f };
    var l = intel.Loader{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.state == .ready);
    chip = .{ .file = f, .dead = true };
    l = .{ .files = shelf.files() };
    const began = now;
    try run(&l, &chip);
    try expect(l.state == .failed and l.why.? == error.NoAnswer and now - began < 8_000_000);
}

test "failures: file missing, signature refused, a piece refused, no start" {
    const f = fake.firmwareFile(&file, false);
    var none = Shelf{ .sfi = null };
    var chip = fake.Chip{ .file = f };
    var l = intel.Loader{ .files = none.files() };
    try run(&l, &chip);
    try expect(l.why.? == error.FirmwareMissing and !chip.restarted and chip.pieces == 0);
    try expectEqualStrings("intel/ibt-19-0-4.sfi", l.name());

    var shelf = Shelf{ .sfi = f };
    chip = .{ .file = f, .bad_signature = true };
    l = .{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.why.? == error.FirmwareRefused and chip.restarted);

    chip = .{ .file = f, .refuse_piece = 9 };
    l = .{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.why.? == error.CommandRefused and l.code == 0x1f and chip.restarted);

    chip = .{ .file = f, .will_not_start = true };
    l = .{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.why.? == error.NotStarted and chip.restarted);

    chip = .{ .file = f, .limited_cce = 1 };
    l = .{ .files = shelf.files() };
    try run(&l, &chip);
    try expect(l.why.? == error.UnsupportedLoading and chip.pieces == 0);
}

test "a damaged file is never sent" {
    const f = fake.firmwareFile(&file, false);
    const v = try intel.parseVersion(&.{ 0, 0x37, 0x13, 0, 0x06, 4, 0, 0, 0, 0 });
    _ = try intel.Firmware.parse(f, v);
    var n: usize = 0;
    while (n < f.len) : (n += 13) try std.testing.expectError(error.BadFirmware, intel.Firmware.parse(f[0..n], v));
    f[10] = 9;
    try std.testing.expectError(error.BadFirmware, intel.Firmware.parse(f, v));
}

test "names: each chip's own file, and linux-firmware's links" {
    var b: [intel.MAX_NAME]u8 = undefined;
    var o: [intel.MAX_NAME]u8 = undefined;
    const V = intel.Version;
    try expectEqualStrings("intel/ibt-11-5.sfi", intel.fileName(&b, V{ .hw_variant = 0x0b, .hw_revision = 9 }, 5, .sfi).?);
    try expectEqualStrings("intel/ibt-12-16.ddc", intel.fileName(&b, V{ .hw_variant = 0x0c }, 16, .ddc).?);
    try expectEqualStrings("intel/ibt-20-1-4.sfi", intel.fileName(&b, V{ .hw_variant = 0x14, .hw_revision = 1, .fw_revision = 4 }, 5, .sfi).?);
    const n = intel.fileName(&b, V{ .hw_variant = 0x13, .hw_revision = 240, .fw_revision = 4 }, 0, .ddc).?;
    try expectEqualStrings("intel/ibt-19-240-4.ddc", n);
    try expectEqualStrings("intel/ibt-19-0-4.ddc", intel.linkedName(&o, n).?);
    try expect(intel.linkedName(&o, "intel/ibt-19-0-4.sfi") == null);
    // AX210 (cnvi 0x41 step 0, cnvr 0x41 step 0) is ibt-0041-0041.
    try expectEqualStrings("intel/ibt-0041-0041.sfi", intel.fileName(&b, V{ .tlv = true, .hw_variant = 0x17, .cnvi_top = 0x410, .cnvr_top = 0x410 }, 0, .sfi).?);
    // (the step comes first in the name: type 0x40 step 1)
    try expectEqualStrings("intel/ibt-1040-0041.sfi", intel.fileName(&b, V{ .tlv = true, .hw_variant = 0x17, .cnvi_top = 0x401, .cnvr_top = 0x410 }, 0, .sfi).?);
}

test "answers that make no sense are refused" {
    try std.testing.expectError(error.CommandRefused, intel.parseVersion(&.{1}));
    try std.testing.expectError(error.UnknownChip, intel.parseVersion(&.{ 0, 0x37, 0x15, 0, 0x06, 4, 0, 0, 0, 0 }));
    try std.testing.expectError(error.BadAnswer, intel.parseVersion(&.{ 0, 0x12, 9, 0, 0 }));
    try std.testing.expectError(error.UnknownChip, intel.parseVersion(&.{0}));
    // (Blazar, 0x1e, wants a loader before its firmware)
    try std.testing.expectError(error.UnknownChip, intel.parseVersion(&.{ 0, 0x12, 4, 0, 0x37, 0x1e, 0, 0x1c, 1, 1 }));
    try std.testing.expect((try intel.parseVersion(&.{ 0, 0x37, 0x08, 0x10, 0x01, 1, 2, 3, 4, 0 })).rom());
}
