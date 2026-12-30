const std = @import("std");
const dsp = @import("intel_dsp.sig");
const fake = @import("intel_dsp_fake.sig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const Device = dsp.Device(fake.Chip);

var ram: [fake.Chip.ram_bytes]u8 align(4096) = undefined;
var file: [fake.file_bytes]u8 = undefined;
var chip: fake.Chip = undefined;
var device: Device = undefined;

fn setup() !void {
    @memset(&ram, 0xee);
    const fw = try dsp.Firmware.parse(fake.firmwareFile(&file));
    chip = .{ .ram = &ram, .image = file[0x300..] };
    chip.powerOn();
    device = .{ .io = &chip, .mem = chip.memory(), .fw = fw };
}

/// The audio core's loop for `ms`, half a millisecond a turn.
fn run(ms: u32) void {
    for (0..ms * 2) |_| {
        device.step();
        chip.pass(500);
    }
}
fn correct() !void {
    if (chip.wrong != 0) {
        std.debug.print("the device objects ({d}): {s}\n", .{ chip.wrong, chip.whatWrong() });
        return error.TestUnexpectedResult;
    }
}

test "firmware file: windows, language, and damaged files" {
    const f = try dsp.Firmware.parse(fake.firmwareFile(&file));
    try expectEqual(@as(u32, 0x81000), f.from_dsp);
    try expectEqual(@as(u32, 0xa0000), f.to_dsp);
    try expectEqual(@as(u32, 0x0301_6001), f.abi);
    try expectEqual(@as(usize, 70_000), f.payload.len);
    for (0..0x304) |n| {
        _ = dsp.Firmware.parse(file[0..n]) catch continue;
        return error.TestUnexpectedResult;
    }
    // Every byte of the manifest, wrong in turn: refused or harmless, never
    // a mailbox outside the DSP's windows.
    for (0..0x300) |n| {
        const was = file[n];
        for ([_]u8{ 0xff, 0x80, 1 }) |x| {
            file[n] = was ^ x;
            const g = dsp.Firmware.parse(&file) catch continue;
            try expect(g.to_dsp >= 0x80000 and g.to_dsp + g.to_dsp_len <= 0x100000);
            try expect(g.from_dsp >= 0x80000 and g.from_dsp + g.from_dsp_len <= 0x100000);
        }
        file[n] = was;
    }
    file[0x203] = 4; // (IPC version 4's language)
    try expectError(error.WrongAbi, dsp.Firmware.parse(&file));
}

test "messages: the bytes Intel's topology for two microphones gives" {
    var b: [dsp.message_max]u8 = undefined;
    const m = dsp.message(6, .{ .pdm = 0, .page_table = 0, .stream_tag = 0 }, &b);
    // sof-hda-generic-2ch: DMIC_CONFIG(1, 2400000, 4800000, 40, 60, 48000,
    // s32le, 200, STEREO_PDM0)
    try expectEqual(@as(usize, 216), m.len);
    const want = [_]u8{ 0, 0x9f, 0x24, 0, 0, 0x3e, 0x49, 0, 0x80, 0xbb, 0, 0, 0, 0, 0, 0, 32, 0, 32, 0, 40, 0, 60, 0, 1, 0, 0, 0 };
    try std.testing.expectEqualSlices(u8, &want, m[60..88]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0 }, m[120..132]);
}

fn tone(n: u64) i32 {
    // 1 kHz at 60 dB below full scale on a constant offset.
    const t: f64 = @floatFromInt(n % 48000);
    return @intFromFloat(2147483.0 * @sin(t * 2.0 * std.math.pi / 48.0) + 40_000_000.0);
}
fn hiss(n: u64) i32 {
    const x: u32 = @truncate((n *% 0x9e3779b97f4a7c15) >> 40);
    return @as(i32, @intCast(x & 0xfffff)) - 0x80000;
}
fn stuck(_: u64) i32 {
    return -2_000_000_000;
}

test "from power off to sound, with the speakers left alone" {
    try setup();
    chip.left = tone;
    chip.right = hiss;
    try device.start();
    var out: [1920]i16 = undefined;
    var periods: u32 = 0;
    var energy: f64 = 0;
    var turn: u32 = 0;
    while (turn < 10_000) : (turn += 1) {
        device.step();
        while (device.take(&out)) {
            periods += 1;
            if (periods > 100) for (0..960) |i| {
                const v: f64 = @floatFromInt(out[2 * i]);
                energy += v * v;
            };
        }
        chip.pass(500);
    }
    try correct();
    try expect(device.live() and chip.boots == 1 and device.lost == 0);
    // (5 s less the boot; the last period may still be on its way)
    try expect(periods >= 240 and chip.captured / 960 - periods <= 1);
    // The tone is 20 dB up (-60 to -40 dBFS peak) and the offset gone.
    const rms = @sqrt(energy / @as(f64, @floatFromInt((periods - 100) * 960)));
    try std.testing.expectApproxEqAbs(@as(f64, 327.68 / std.math.sqrt2), rms, 3);
    const order = [_]u32{ 0x30010000, 0x30200000, 0x30010000, 0x30100000, 0x30030000, 0x30030000, 0x80010000, 0x30130000, 0x60010000, 0x60040000 };
    try std.testing.expectEqualSlices(u32, &order, chip.messages[0..chip.message_count]);
    try expect(chip.said("firmware 2.2 running (ABI 3016001)") and chip.said("microphones on") and chip.said("position from DPIB; playback stream as before"));
    // Its clocks and power are the firmware's; the link stays awake.
    try expect(chip.config[0] == 0 and chip.config[1] == 0xa and chip.hda[0x1048] == 0x8c and chip.hda[0x1031] == 0);
    device.stop();
    run(100);
    try expect(chip.untouched() and !device.live() and !device.take(&out));
    try correct();
}

test "what is captured is what the microphones gave, in order, across the ring's end" {
    try setup();
    const Square = struct {
        fn ripple(n: u64) i32 {
            return if ((n / 24) % 2 == 0) 6_553_600 else -6_553_600;
        }
    };
    chip.left = Square.ripple;
    chip.right = Square.ripple;
    try device.start();
    var out: [1920]i16 = undefined;
    var got: u64 = 0;
    for (0..12_000) |_| {
        device.step();
        while (device.take(&out)) {
            if (got > 100 * 960) for (0..960) |i| {
                const high = ((got + i) / 24) % 2 == 0;
                if ((out[2 * i] > 0) != high or out[2 * i] != out[2 * i + 1]) return error.TestUnexpectedResult;
            };
            got += 960;
        }
        chip.pass(500);
    }
    try expect(got > 5 * 48_000);
    try correct();
}

test "a loop that comes late loses the oldest sound, not its place" {
    try setup();
    chip.left = hiss;
    chip.right = hiss;
    try device.start();
    run(1000);
    var out: [1920]i16 = undefined;
    while (device.take(&out)) {}
    const before = device.lost;
    for (0..20) |_| {
        chip.pass(260_000); // (the ring is 320 ms)
        device.step();
        var n: u32 = 0;
        while (device.take(&out)) n += 1;
        try expect(n >= 12 and n <= 14);
    }
    try expectEqual(before, device.lost);
    // Nobody takes for a second: the newest, and the rest counted.
    run(1000);
    try expect(device.take(&out) and !device.take(&out));
    try expect(device.lost > before + 45);
    try correct();
}

test "a wire without a microphone is not listened to; one microphone is on both sides" {
    try setup();
    try device.start();
    var out: [1920]i16 = undefined;
    for ([_]struct { l: *const fn (u64) i32, r: *const fn (u64) i32, live: bool }{
        .{ .l = fake.Chip.silence, .r = fake.Chip.silence, .live = false },
        .{ .l = stuck, .r = stuck, .live = false },
        .{ .l = stuck, .r = hiss, .live = true },
    }) |case| {
        try setup();
        chip.left = case.l;
        chip.right = case.r;
        try device.start();
        for (0..6000) |_| {
            device.step();
            while (device.take(&out)) {}
            chip.pass(500);
        }
        try expectEqual(case.live, device.live());
    }
    run(40);
    try expect(device.take(&out));
    try expect(out[1000] == out[1001] and out[1002] == out[1003]);
    try correct();
}

test "a position register that stays at 0 beside one that moves" {
    try setup();
    chip.dpib_dead = true;
    chip.left = hiss;
    try device.start();
    run(3000);
    try expect(device.state == .running and device.total > 100 * dsp.period_bytes and chip.said("position from LPIB"));
    try correct();
}

test "every way the start fails: said, tried again, and all put back" {
    const Case = struct { name: []const u8, line: []const u8, tries: u32 };
    for ([_]Case{
        .{ .name = "no_power", .line = "the DSP does not power up", .tries = 0 },
        .{ .name = "no_answer", .line = "the DSP's ROM does not answer", .tries = 3 },
        .{ .name = "rom_stuck", .line = "the DSP's ROM does not start", .tries = 3 },
        .{ .name = "refuse_image", .line = "the DSP refused the firmware", .tries = 3 },
        .{ .name = "no_ready", .line = "the firmware does not report", .tries = 3 },
        .{ .name = "refuse", .line = "message 60010000 refused: -22", .tries = 1 },
        .{ .name = "mute", .line = "the firmware does not answer", .tries = 3 },
    }) |case| {
        try setup();
        inline for (.{ "no_power", "no_answer", "refuse_image", "no_ready" }) |f| {
            if (std.mem.eql(u8, case.name, f)) @field(chip, f) = true;
        }
        if (std.mem.eql(u8, case.name, "rom_stuck")) chip.rom_stuck = 1000;
        if (std.mem.eql(u8, case.name, "refuse")) chip.refuse = 0x6001_0000;
        if (std.mem.eql(u8, case.name, "mute")) chip.mute = 0x3010_0000;
        try device.start();
        run(15_000);
        errdefer std.debug.print("case {s}: {s}\n", .{ case.name, chip.log[0..chip.log_len] });
        try correct();
        try expect(device.failedForGood() and chip.untouched());
        try expect(chip.said(case.line) and chip.said("the DSP is off again"));
        try expectEqual(case.tries, chip.boots);
    }
}

test "a ROM that starts at the second try, a panic, and a capture that stops" {
    try setup();
    chip.rom_stuck = 2;
    chip.left = hiss;
    try device.start();
    run(2000);
    try expect(device.state == .running and chip.boots == 2);
    chip.notice();
    run(2);
    try expect(chip.said("notice 600a0003") and device.state == .running and !chip.dsp_waits);
    chip.panic();
    run(2000);
    try expect(chip.said("the firmware stopped") and chip.boots == 3 and device.state == .running);
    chip.stall_capture = true;
    run(3000);
    // (the attempts are used up)
    try expect(chip.said("the capture stopped") and device.failedForGood() and chip.untouched());
    try correct();
}

test "a controller without what this needs is only read" {
    try setup();
    chip.hda[0x716] = 0;
    std.mem.writeInt(u32, chip.hda[0x700..][0..4], 0x0007_0500, .little);
    try expectError(error.NoDecoupling, device.start());
    std.mem.writeInt(u16, chip.hda[0..2], (0x4401 & 0xf0ff) | 0x0200, .little);
    try expectError(error.NoStreams, device.start());
    @memset(&chip.hda, 0xff);
    try expectError(error.NoRegisters, device.start());
    run(10);
    try expect(chip.config[0] == 0 and chip.config[1] == 0xa and device.failedForGood());
    try correct();
}

fn nhlt(out: []u8, array: u8, channels: u16, pdm: u32) []u8 {
    @memset(out, 0);
    @memcpy(out[0..4], "NHLT");
    out[36] = 2;
    // A Bluetooth endpoint on a serial port, then the microphones.
    std.mem.writeInt(u32, out[37..41], 24, .little);
    out[41] = 3;
    const e = out[61..];
    const blob = 36;
    const len: u32 = 23 + 3 + 1 + 44 + blob;
    std.mem.writeInt(u32, e[0..4], len, .little);
    e[4] = 2;
    std.mem.writeInt(u16, e[6..8], 0x8086, .little);
    e[17] = 1;
    std.mem.writeInt(u32, e[19..23], 3, .little);
    e[24] = 1;
    e[25] = array;
    e[26] = 1;
    std.mem.writeInt(u16, e[27..29], 0xfffe, .little);
    std.mem.writeInt(u16, e[29..31], channels, .little);
    std.mem.writeInt(u32, e[67..71], blob, .little);
    std.mem.writeInt(u32, e[71 + 24 ..][0..4], 1, .little);
    std.mem.writeInt(u32, e[71 + 32 ..][0..4], pdm, .little);
    std.mem.writeInt(u32, out[4..8], 61 + len, .little);
    return out[0 .. 61 + len];
}

test "NHLT: how many microphones, on which PDM lines, and damaged tables" {
    var b: [512]u8 = undefined;
    try expectEqual(dsp.Microphones{ .count = 2, .pdm_mask = 1 }, dsp.nhltMicrophones(nhlt(&b, 0xa, 2, 1)).?);
    try expectEqual(dsp.Microphones{ .count = 4, .pdm_mask = 3 }, dsp.nhltMicrophones(nhlt(&b, 0xc, 2, 3)).?);
    try expectEqual(dsp.Microphones{ .count = 2, .pdm_mask = 2 }, dsp.nhltMicrophones(nhlt(&b, 0, 2, 2)).?);
    const t = nhlt(&b, 0xa, 2, 1);
    t[61 + 4] = 3;
    try expect(dsp.nhltMicrophones(t) == null);
    t[61 + 4] = 2;
    for (0..t.len) |n| _ = dsp.nhltMicrophones(t[0..n]);
    for (0..t.len) |n| for ([_]u8{ 0xff, 0x80, 1 }) |x| {
        t[n] ^= x;
        _ = dsp.nhltMicrophones(t);
        t[n] ^= x;
    };
}

// The real file is not in this repository. Copy sof-bin's (v2026.09.2,
// v2.2.x/sof-v2.2/intel-signed/sof-tgl.ri) to the current directory for it.
test "the released sof-tgl.ri, loaded byte for byte" {
    var buffer: [600_000]u8 = undefined;
    const real = std.Io.Dir.cwd().readFile(std.testing.io, "sof-tgl.ri", &buffer) catch return error.SkipZigTest;
    try setup();
    device.fw = try dsp.Firmware.parse(real);
    try expect(device.fw.payload.len == 524_288 and device.fw.from_dsp == 0x81000 and device.fw.to_dsp == 0xa0000 and device.fw.to_dsp_len == 0x2000);
    chip.image = real[0x300..];
    chip.left = hiss;
    try device.start();
    run(2000);
    try expect(device.state == .running);
    try correct();
}
