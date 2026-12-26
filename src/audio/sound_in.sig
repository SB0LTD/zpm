//! The sound of a WAV file held in memory as 16 kHz mono, from any place in
//! it. The rate is changed with a windowed sinc, so nothing above 8 kHz folds
//! back. No state between calls, no copy of the file.
const std = @import("std");
const wav = @import("wav_read");

pub const RATE = 16_000;
pub const Error = wav.Error || error{Empty};

pub const Source = struct {
    info: wav.Info,
    data: []const u8,
    rate: u32,
    /// Samples a channel.
    frames: usize,

    pub fn open(file: []const u8) Error!Source {
        const info = try wav.parse(file, file.len);
        if (info.rate < 4000 or info.rate > 384_000) return error.Unsupported;
        const from: usize = @intCast(@min(info.offset, file.len));
        const frames: usize = @intCast(info.frames());
        if (frames == 0) return error.Empty;
        return .{ .info = info, .data = file[from..][0..@intCast(info.bytes)], .rate = info.rate, .frames = frames };
    }

    /// Samples at 16 kHz.
    pub fn samples(self: *const Source) usize {
        return @intCast((@as(u64, self.frames) * RATE + self.rate - 1) / self.rate);
    }

    /// The channels' mean at one place; silence outside.
    fn mono(self: *const Source, frame: isize) f32 {
        if (frame < 0 or frame >= self.frames) return 0;
        const n = self.info.frameBytes();
        return self.info.mono(self.data[@as(usize, @intCast(frame)) * n ..][0..n]);
    }
};

/// Zero crossings of the sinc on each side.
const reach = 16;
const max_phases = 2048;
const max_table = 1 << 19;

/// The filter for one rate; about 4 MB, keep it static.
pub const Resampler = struct {
    source: Source,
    step: u64,
    phases: u64,
    taps: usize,
    /// Fewer than `phases` when they would be too many.
    kept: usize,
    table: [max_table]f32,
    mono: [chunk + 2 * 512]f32,

    const chunk = 1 << 16;

    pub fn init(self: *Resampler, source: Source) void {
        const common = std.math.gcd(RATE, source.rate);
        self.source = source;
        self.phases = RATE / common;
        self.step = source.rate / common;
        // Going down, the filter is wider by the same factor.
        const stretch = @max(1, @as(f64, @floatFromInt(source.rate)) / RATE);
        self.taps = 2 * @as(usize, @intFromFloat(@ceil(reach * stretch)));
        self.kept = @min(self.phases, max_phases, max_table / self.taps);
        if (self.phases == 1 and self.step == 1) return;
        const half: f64 = @floatFromInt(self.taps / 2);
        // A little below half of the lower rate, where the filter falls.
        const cut = 0.95 / stretch;
        for (0..self.kept) |p| {
            const row = self.table[p * self.taps ..][0..self.taps];
            var sum: f64 = 0;
            for (row, 0..) |*w, i| {
                const x = @as(f64, @floatFromInt(i)) - (half - 1) - @as(f64, @floatFromInt(p)) / @as(f64, @floatFromInt(self.kept));
                const v = if (@abs(x) >= half) 0 else sinc(cut * x) * bend(x / half);
                w.* = @floatCast(v);
                sum += v;
            }
            for (row) |*w| w.* = @floatCast(w.* / sum);
        }
    }

    fn sinc(x: f64) f64 {
        return if (@abs(x) < 1e-9) 1 else @sin(std.math.pi * x) / (std.math.pi * x);
    }
    /// Blackman window over -1..1.
    fn bend(x: f64) f64 {
        return 0.42 + 0.5 * @cos(std.math.pi * x) + 0.08 * @cos(2 * std.math.pi * x);
    }

    /// Samples from `start` on; silence past the end.
    pub fn read(self: *Resampler, start: usize, out: []f32) void {
        if (self.phases == 1 and self.step == 1) {
            for (out, start..) |*x, i| x.* = self.source.mono(@intCast(i));
            return;
        }
        const half: isize = @intCast(self.taps / 2);
        // Fetched ahead by the piece; `base` is the frame of mono[0].
        var base: isize = 0;
        var have: isize = 0;
        for (out, start..) |*x, n| {
            const place = @as(u64, n) * self.step;
            const first = @as(isize, @intCast(place / self.phases)) - half + 1;
            if (have == 0 or first < base or first + @as(isize, @intCast(self.taps)) > base + have) {
                base = first;
                have = @min(self.mono.len, @max(self.taps, (out.len + start - n) * self.step / self.phases + self.taps + 1));
                for (self.mono[0..@intCast(have)], 0..) |*m, i| m.* = self.source.mono(base + @as(isize, @intCast(i)));
            }
            var phase = (place % self.phases) * self.kept / self.phases;
            phase = @min(phase, self.kept - 1);
            const row = self.table[phase * self.taps ..][0..self.taps];
            const in = self.mono[@intCast(first - base)..][0..self.taps];
            var sum: @Vector(8, f32) = @splat(0);
            var i: usize = 0;
            while (i + 8 <= row.len) : (i += 8) sum += @as(@Vector(8, f32), row[i..][0..8].*) * @as(@Vector(8, f32), in[i..][0..8].*);
            var total = @reduce(.Add, sum);
            while (i < row.len) : (i += 1) total += row[i] * in[i];
            x.* = total;
        }
    }
};

const testing = std.testing;

fn tone(out: []u8, rate: u32, channels: u16, hz: f64, frames: usize) []const u8 {
    const size: u32 = @intCast(frames * channels * 2);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + size, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little);
    std.mem.writeInt(u16, out[22..24], channels, .little);
    std.mem.writeInt(u32, out[24..28], rate, .little);
    std.mem.writeInt(u32, out[28..32], rate * channels * 2, .little);
    std.mem.writeInt(u16, out[32..34], channels * 2, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], size, .little);
    for (0..frames) |i| for (0..channels) |c| {
        const x = @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate)));
        std.mem.writeInt(i16, out[44 + (i * channels + c) * 2 ..][0..2], @intFromFloat(x * 16384), .little);
    };
    return out[0 .. 44 + size];
}

test "a tone keeps its height and place at every rate, and one too high goes" {
    const S = struct {
        var file: [1 << 19]u8 = undefined;
        var resampler: Resampler = undefined;
        var out: [8000]f32 = undefined;
    };
    for ([_]u32{ 8000, 16000, 22050, 24000, 44100, 48000, 44056 }) |rate| {
        const source = try Source.open(tone(&S.file, rate, 2, 1000, rate));
        try testing.expectEqual(@as(usize, 16000), source.samples());
        S.resampler.init(source);
        S.resampler.read(4000, &S.out);
        var worst: f64 = 0;
        for (S.out, 4000..) |x, i| worst = @max(worst, @abs(x - 0.5 * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(i)) / RATE)));
        try testing.expect(worst < 2e-3);
    }
    S.resampler.init(try Source.open(tone(&S.file, 48000, 1, 11000, 48000)));
    S.resampler.read(4000, &S.out);
    for (S.out) |x| try testing.expect(@abs(x) < 1e-3);
}

test "a cut file gives what is there, an empty one an error" {
    var file: [4096]u8 = undefined;
    const good = tone(&file, 16000, 1, 500, 1000);
    try testing.expectEqual(@as(usize, 100), (try Source.open(good[0..244])).frames);
    if (Source.open(good[0..44])) |_| return error.TestUnexpectedResult else |_| {}
    if (Source.open("")) |_| return error.TestUnexpectedResult else |_| {}
}
