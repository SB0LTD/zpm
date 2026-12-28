//! The sound of a clip out of its latents, on the processor: a coder that
//! makes a mel spectrogram, and a voice that makes samples of it. Both are
//! parts of ACE-Step v1 (ACE-Music/ACE-Step-v1-3.5B, Apache-2.0):
//! `music_dcae_f8c8` and `music_vocoder`. Written after diffusers'
//! autoencoder_dc.py, attention_processor.py and sana_transformer.py
//! (v0.33.1, Apache-2.0) and ACE-Step's music_dcae_pipeline.py and
//! music_vocoder.py (Apache-2.0).
//!
//! Five seconds of sound are some seconds of work, so this needs no card.
const std = @import("std");
const gen = @import("image_gen");
const plain = gen.plain;
pub const Worker = plain.Worker;
pub const File = plain.File;
pub const Map = plain.Map;
pub const Error = plain.Error;
const wrong = gen.weights.wrong;

/// Latents of one frame of sound: [high][channel].
pub const high = 16;
pub const channels = 8;
pub const values = high * channels;
/// Frames of sound that a model may make at once.
pub const max_frames = 80;
/// Rows of the spectrogram for one frame, and samples for one row.
const rows_each = 8;
const row_samples = 512;
/// Samples for one frame of latents.
pub const frame_samples = rows_each * row_samples;
/// Samples in a second, as the clip model was taught (fifty rows a second).
pub const rate = 25_600;
/// Memory for a worker.
pub const memory_bytes = 640 << 20;

const mel_high = 128;
/// What the model's latents were divided by and moved by.
const latent_scale = 0.1786;
const latent_shift = -1.9091;
const mel_least = -11.0;
const mel_most = 3.0;

/// Frames of sound that belong to so many seconds of film.
pub fn framesOf(pictures: usize, fps: usize) usize {
    // As the reference: 25,600 samples a second, 4,096 to a frame, one more
    // for what is begun.
    return (pictures * rate + fps * frame_samples - 1) / (fps * frame_samples);
}

/// Both files, looked through for their form.
pub const Voice = struct {
    coder: File = .{},
    voice: File = .{},

    pub fn open(self: *Voice, coder: []const u8, voice: []const u8) Error!void {
        gen.weights.file_name = "coder.safetensors";
        try self.coder.open(coder);
        _ = try self.coder.tensor("decoder.conv_in.weight", &.{ 1024, channels, 3, 3 });
        _ = try self.coder.tensor("decoder.conv_out.weight", &.{ 2, 128, 3, 3 });
        gen.weights.file_name = "voice.safetensors";
        try self.voice.open(voice);
        _ = try self.voice.tensor("backbone.channel_layers.0.0.weight", &.{ 128, mel_high, 7 });
        _ = try self.voice.tensor("head.conv_post.weight_v", &.{ 1, 8, 13 });
    }

    /// latents[frame][high][channel] to `frames * frame_samples` samples
    /// between -1 and 1.
    pub fn decode(self: *const Voice, w: *Worker, latents: []const f32, frames: usize, out: []f32) Error!void {
        const mark = w.used;
        defer w.used = mark;
        std.debug.assert(latents.len == frames * values and out.len == frames * frame_samples);
        const mel = try w.map(1, frames * rows_each, mel_high);
        try self.spectrogram(w, latents, frames, mel);
        w.show("mel", mel);
        try self.speak(w, mel, out);
    }

    /// The first of the coder's two channels, [row][128], in the voice's
    /// numbers.
    fn spectrogram(self: *const Voice, w: *Worker, latents: []const f32, frames: usize, to: Map) Error!void {
        const mark = w.used;
        defer w.used = mark;
        const f = &self.coder;
        const in = try w.map(high, frames, channels);
        for (0..frames) |t| for (0..high) |p| {
            for (in.at(p, t), latents[(t * high + p) * channels ..][0..channels]) |*x, l| x.* = l / latent_scale + latent_shift;
        };
        // The last level is eight times as large as the first.
        const most = 1024 * high * frames * 8;
        const a = try w.take(most);
        const b = try w.take(most);
        var x: Map = .{ .h = high, .w = frames, .c = 1024, .x = a[0 .. high * frames * 1024] };
        try w.conv(f, in, x, .{ .k = 3, .pad = 1 }, "decoder.conv_in", .{});
        const again = 1024 / channels;
        for (0..x.h * x.w) |i| for (x.x[i * 1024 ..][0..1024], 0..) |*v, c| {
            v.* += in.x[i * channels + c / again];
        };
        for (0..3) |i| try glance(w, f, x, i);
        w.show("coder.3", x);
        var spare: []f32 = b;
        var used: []f32 = a;
        for ([_]usize{ 2, 1, 0 }) |level| {
            const c = x.c / 2;
            const next: Map = .{ .h = x.h * 2, .w = x.w * 2, .c = c, .x = spare[0 .. x.h * x.w * 4 * c] };
            try enlarge(w, f, x, next, level);
            std.mem.swap([]f32, &spare, &used);
            x = next;
            for (1..4) |i| try self.settle(w, x, level, i);
            var stage: [16]u8 = undefined;
            w.show(std.fmt.bufPrint(&stage, "coder.{d}", .{level}) catch unreachable, x);
        }
        try rms(w, f, x, "decoder.norm_out", .{});
        try w.bend(x.x, .relu);
        const two: Map = .{ .h = x.h, .w = x.w, .c = 2, .x = spare[0 .. x.h * x.w * 2] };
        try w.conv(f, x, two, .{ .k = 3, .pad = 1 }, "decoder.conv_out", .{});
        std.debug.assert(to.w == x.w and to.c == x.h);
        for (0..x.w) |t| for (to.at(0, t), 0..) |*v, y| {
            v.* = (two.at(y, t)[0] * 0.5 + 0.5) * (mel_most - mel_least) + mel_least;
        };
    }

    /// Two convolutions, added to what went in.
    fn settle(self: *const Voice, w: *Worker, x: Map, level: usize, i: usize) Error!void {
        const mark = w.used;
        defer w.used = mark;
        const f = &self.coder;
        const between = try w.map(x.h, x.w, x.c);
        const y = try w.map(x.h, x.w, x.c);
        const form: Worker.Shape = .{ .k = 3, .pad = 1 };
        try w.conv(f, x, between, form, "decoder.up_blocks.{d}.{d}.conv1", .{ level, i });
        try w.bend(between.x, .silu);
        try w.conv(f, between, y, .{ .k = 3, .pad = 1, .biased = false }, "decoder.up_blocks.{d}.{d}.conv2", .{ level, i });
        try rms(w, f, y, "decoder.up_blocks.{d}.{d}.norm", .{ level, i });
        plain.add(x.x, y.x, 1);
        try w.told();
    }

    // ── The voice ───────────────────────────────────────────────────────────

    fn speak(self: *const Voice, w: *Worker, mel: Map, out: []f32) Error!void {
        const f = &self.voice;
        const n = mel.w;
        const mark = w.used;
        defer w.used = mark;
        const first = try w.take(n * 1024);
        const second = try w.take(n * 1024);
        // The rows at both ends go on for three more.
        var x: Map = .{ .h = 1, .w = n, .c = 128, .x = first[0 .. n * 128] };
        {
            const inside = w.used;
            defer w.used = inside;
            const wide = try w.map(1, n + 6, mel_high);
            for (0..n + 6) |t| @memcpy(wide.at(0, t), mel.at(0, @min(n - 1, t -| 3)));
            try line(w, f, wide, x, .{ .k = 7 }, false, "backbone.channel_layers.0.0", .{});
        }
        try w.layerNorm(f, x, 1e-6, "backbone.channel_layers.0.1", .{});
        var there: []f32 = second;
        var here: []f32 = first;
        for ([_]usize{ 128, 256, 384, 512 }, [_]usize{ 3, 3, 9, 3 }, 0..) |c, depth, stage| {
            if (stage != 0) {
                try w.layerNorm(f, x, 1e-6, "backbone.channel_layers.{d}.0", .{stage});
                const next: Map = .{ .h = 1, .w = n, .c = c, .x = there[0 .. n * c] };
                try line(w, f, x, next, .{ .k = 1 }, false, "backbone.channel_layers.{d}.1", .{stage});
                std.mem.swap([]f32, &there, &here);
                x = next;
            }
            for (0..depth) |i| try mixed(w, f, x, stage, i);
        }
        try w.layerNorm(f, x, 1e-6, "backbone.norm", .{});
        w.show("voice.backbone", x);

        var long = n;
        var wide: usize = 1024;
        // The longest a level gets: half as wide, and at first four times as long.
        const at = [2][]f32{ try w.take(n * 1024 * 8), try w.take(n * 1024 * 8) };
        const sum = try w.take(n * 1024 * 8);
        var now: Map = .{ .h = 1, .w = n, .c = wide, .x = at[0][0 .. n * wide] };
        try line(w, f, x, now, .{ .k = 13, .pad = 6 }, true, "head.conv_pre", .{});
        for (steps, 0..) |by, i| {
            try w.bend(now.x, .silu);
            long *= by;
            wide /= 2;
            const next: Map = .{ .h = 1, .w = long, .c = wide, .x = at[(i + 1) % 2][0 .. long * wide] };
            try longer(w, f, now, next, by, i);
            const all = sum[0 .. long * wide];
            @memset(all, 0);
            for (kernels_, 0..) |k, j| {
                try self.echoes(w, next, all, k, i * kernels_.len + j);
                try w.told();
            }
            for (next.x, all) |*v, s| v.* = s / 4;
            now = next;
        }
        w.show("voice.head", now);
        try w.bend(now.x, .silu);
        std.debug.assert(out.len == long);
        const last: Map = .{ .h = 1, .w = long, .c = 1, .x = out };
        try line(w, f, now, last, .{ .k = 13, .pad = 6 }, true, "head.conv_post", .{});
        for (out) |*v| v.* = std.math.tanh(v.*);
    }
    const steps = [_]usize{ 4, 4, 2, 2, 2, 2, 2 };
    const kernels_ = [4]usize{ 3, 7, 11, 13 };

    /// Adds one of a level's four nets of `x` to `sum`.
    fn echoes(self: *const Voice, w: *Worker, x: Map, sum: []f32, k: usize, net: usize) Error!void {
        const mark = w.used;
        defer w.used = mark;
        const f = &self.voice;
        const y = try w.map(1, x.w, x.c);
        const a = try w.map(1, x.w, x.c);
        const b = try w.map(1, x.w, x.c);
        @memcpy(y.x, x.x);
        for ([_]usize{ 1, 3, 5 }, 0..) |apart, i| {
            @memcpy(a.x, y.x);
            try w.bend(a.x, .silu);
            try line(w, f, a, b, .{ .k = k, .pad = (k - 1) * apart / 2, .apart = apart }, true, "head.resblocks.{d}.convs1.{d}", .{ net, i });
            try w.bend(b.x, .silu);
            try line(w, f, b, a, .{ .k = k, .pad = (k - 1) / 2 }, true, "head.resblocks.{d}.convs2.{d}", .{ net, i });
            plain.add(y.x, a.x, 1);
        }
        plain.add(sum, y.x, 1);
    }
};

/// Twice as high and wide: a convolution of each place four times, and the
/// channels themselves spread over the four.
fn enlarge(w: *Worker, f: *const File, x: Map, to: Map, level: usize) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const big = try w.map(to.h, to.w, x.c);
    for (0..big.h) |y| for (0..big.w) |u| @memcpy(big.at(y, u), x.at(y / 2, u / 2));
    try w.conv(f, big, to, .{ .k = 3, .pad = 1 }, "decoder.up_blocks.{d}.0.conv", .{level});
    // Each channel twice, then four after each other become one's four places.
    for (0..to.h) |y| for (0..to.w) |u| {
        const place = (y % 2) * 2 + u % 2;
        const from = x.at(y / 2, u / 2);
        for (to.at(y, u), 0..) |*v, c| v.* += from[(c * 4 + place) / 2];
    };
}

/// A block of the coder's widest level: attention over all places, then a
/// gated feed-forward part that looks at the places beside.
fn glance(w: *Worker, f: *const File, x: Map, i: usize) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const c = x.c;
    const n = x.h * x.w;
    {
        const inside = w.used;
        defer w.used = inside;
        // Asked, offered and given, once as they are and once mixed with
        // their neighbours'.
        const all = try w.map(x.h, x.w, 3 * c);
        {
            const one = try w.map(x.h, x.w, c);
            try w.linear(f, x, one, false, "decoder.up_blocks.3.{d}.attn.to_q", .{i});
            plain.put(one, all, 0);
            try w.linear(f, x, one, false, "decoder.up_blocks.3.{d}.attn.to_k", .{i});
            plain.put(one, all, c);
            try w.linear(f, x, one, false, "decoder.up_blocks.3.{d}.attn.to_v", .{i});
            plain.put(one, all, 2 * c);
        }
        const near = try w.map(x.h, x.w, 3 * c);
        const both = try w.map(x.h, x.w, 2 * c);
        {
            const deep = try w.map(x.h, x.w, 3 * c);
            const five = try w.numbers(f, &.{ 3 * c, 1, 5, 5 }, "decoder.up_blocks.3.{d}.attn.to_qkv_multiscale.0.proj_in.weight", .{i});
            try apartly(w, all, deep, 5, five, null);
            const groups = try w.numbers(f, &.{ 3 * c, lanes, 1, 1 }, "decoder.up_blocks.3.{d}.attn.to_qkv_multiscale.0.proj_out.weight", .{i});
            const Job = struct {
                in: Map,
                out: Map,
                matrix: []const f32,
                pub fn run(j: *const @This(), at: usize, _: []f32) void {
                    const from = j.in.x[at * j.in.c ..][0..j.in.c];
                    for (j.out.x[at * j.out.c ..][0..j.out.c], 0..) |*v, o| {
                        var sum: f32 = 0;
                        for (from[o / lanes * lanes ..][0..lanes], j.matrix[o * lanes ..][0..lanes]) |a, b| sum += a * b;
                        v.* = sum;
                    }
                }
            };
            const job: Job = .{ .in = deep, .out = near, .matrix = groups };
            try w.share(n, 0, &job);
        }
        // Group g of 64 has the lanes 96 g .. 96 g + 96 of all six thousand:
        // 32 that ask, 32 that offer, 32 that give.
        const Look = struct {
            all: Map,
            near: Map,
            out: Map,
            pub fn run(j: *const @This(), g: usize, _: []f32) void {
                const per = 32;
                const from = if (g < per) j.all else j.near;
                const first = (g % per) * 3 * lanes;
                const places = from.h * from.w;
                var told: [lanes + 1][lanes]f64 = @splat(@splat(0));
                for (0..places) |p| {
                    const t = from.x[p * from.c + first ..][0 .. 3 * lanes];
                    for (t[lanes..][0..lanes], 0..) |k_, kk| {
                        if (!(k_ > 0)) continue;
                        for (t[2 * lanes ..][0..lanes], 0..) |v, vv| told[vv][kk] += @as(f64, k_) * v;
                        told[lanes][kk] += k_;
                    }
                }
                for (0..places) |p| {
                    const q = from.x[p * from.c + first ..][0..lanes];
                    var weight: f64 = 1e-15;
                    for (q, told[lanes]) |a, b| weight += @max(0, a) * b;
                    for (j.out.x[p * j.out.c + g * lanes ..][0..lanes], 0..) |*to, vv| {
                        var sum: f64 = 0;
                        for (q, told[vv]) |a, b| sum += @max(0, a) * b;
                        to.* = @floatCast(sum / weight);
                    }
                }
            }
        };
        const look: Look = .{ .all = all, .near = near, .out = both };
        try w.share(2 * c / lanes, 0, &look);
        const y = try w.map(x.h, x.w, c);
        try w.linear(f, both, y, false, "decoder.up_blocks.3.{d}.attn.to_out", .{i});
        try rms(w, f, y, "decoder.up_blocks.3.{d}.attn.norm_out", .{i});
        plain.add(x.x, y.x, 1);
    }
    const hidden = 8 * c;
    const up = try w.map(x.h, x.w, hidden);
    try w.conv(f, x, up, .{ .k = 1 }, "decoder.up_blocks.3.{d}.conv_out.conv_inverted", .{i});
    try w.bend(up.x, .silu);
    const beside = try w.map(x.h, x.w, hidden);
    {
        const inside = w.used;
        defer w.used = inside;
        const three = try w.numbers(f, &.{ hidden, 1, 3, 3 }, "decoder.up_blocks.3.{d}.conv_out.conv_depth.weight", .{i});
        const bias = try w.numbers(f, &.{hidden}, "decoder.up_blocks.3.{d}.conv_out.conv_depth.bias", .{i});
        try apartly(w, up, beside, 3, three, bias);
    }
    const half: Map = .{ .h = x.h, .w = x.w, .c = hidden / 2, .x = up.x[0 .. n * hidden / 2] };
    for (0..n) |p| for (half.x[p * half.c ..][0..half.c], beside.x[p * hidden ..][0..half.c], beside.x[p * hidden + half.c ..][0..half.c]) |*to, a, g| {
        to.* = a * g / (1 + @exp(-g));
    };
    const y = try w.map(x.h, x.w, c);
    try w.conv(f, half, y, .{ .k = 1, .biased = false }, "decoder.up_blocks.3.{d}.conv_out.conv_point", .{i});
    try rms(w, f, y, "decoder.up_blocks.3.{d}.conv_out.norm", .{i});
    plain.add(x.x, y.x, 1);
    try w.told();
}
/// Numbers a head of the coder's attention works with.
const lanes = 32;

/// A convolution in which each channel sees only itself; matrix [channel][k][k].
fn apartly(w: *Worker, in: Map, out: Map, k: usize, matrix: []const f32, bias: ?[]const f32) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const c = in.c;
    const down = if (in.h == 1) 1 else k;
    std.debug.assert(matrix.len == c * down * k and out.c == c and in.w == out.w);
    const turned = try w.take(matrix.len);
    for (0..c) |o| for (0..down * k) |p| {
        turned[p * c + o] = matrix[o * down * k + p];
    };
    const Job = struct {
        in: Map,
        out: Map,
        down: usize,
        k: usize,
        matrix: []const f32,
        bias: ?[]const f32,
        const each = 32;
        pub fn run(j: *const @This(), part: usize, _: []f32) void {
            const deep = j.in.c;
            for (part * each..@min(j.in.h * j.in.w, (part + 1) * each)) |at| {
                const y = at / j.in.w;
                const x = at % j.in.w;
                const to = j.out.x[at * deep ..][0..deep];
                plain.clear(to, deep, j.bias);
                for (0..j.down) |v| for (0..j.k) |u| {
                    const row = y + v;
                    const column = x + u;
                    if (row < j.down / 2 or row - j.down / 2 >= j.in.h or column < j.k / 2 or column - j.k / 2 >= j.in.w) continue;
                    for (to, j.in.at(row - j.down / 2, column - j.k / 2), j.matrix[(v * j.k + u) * deep ..][0..deep]) |*o, a, b| o.* += a * b;
                };
            }
        }
    };
    const job: Job = .{ .in = in, .out = out, .down = down, .k = k, .matrix = turned, .bias = bias };
    try w.share((in.h * in.w + Job.each - 1) / Job.each, 0, &job);
}

/// Each place by the root of its mean square, then a scale and a shift.
fn rms(w: *Worker, f: *const File, m: Map, comptime name: []const u8, args: anytype) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const scale = try w.numbers(f, &.{m.c}, name ++ ".weight", args);
    const shift = try w.numbers(f, &.{m.c}, name ++ ".bias", args);
    const n: f32 = @floatFromInt(m.c);
    for (0..m.h * m.w) |i| {
        const x = m.x[i * m.c ..][0..m.c];
        var sum: f32 = 0;
        for (x) |v| sum += v * v;
        const by = 1 / @sqrt(sum / n + 1e-5);
        for (x, scale, shift) |*v, s, b| v.* = v.* * by * s + b;
    }
}

// ── Layers over time alone ──────────────────────────────────────────────────

const Form = struct { k: usize, pad: usize = 0, apart: usize = 1 };

/// PyTorch's Conv1d. `normed`: the file has a direction and a length for each
/// output instead of the numbers.
fn line(w: *Worker, f: *const File, in: Map, out: Map, form: Form, normed: bool, comptime name: []const u8, args: anytype) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const k = form.k;
    const matrix = try w.take(out.c * k * in.c);
    {
        const inside = w.used;
        defer w.used = inside;
        const from = if (normed) try lengths(w, f, &.{ out.c, in.c, k }, name, args) else try w.numbers(f, &.{ out.c, in.c, k }, name ++ ".weight", args);
        for (0..out.c) |o| for (0..in.c) |c| for (0..k) |i| {
            matrix[(o * k + i) * in.c + c] = from[(o * in.c + c) * k + i];
        };
    }
    const bias = try w.numbers(f, &.{out.c}, name ++ ".bias", args);
    std.debug.assert(out.w + (k - 1) * form.apart == in.w + 2 * form.pad);
    const Job = struct {
        in: Map,
        out: Map,
        form: Form,
        matrix: []const f32,
        bias: []const f32,
        const each = 24;
        pub fn run(j: *const @This(), part: usize, patches: []f32) void {
            const c = j.in.c;
            const long = j.form.k * c;
            const start = part * each;
            const n = @min(each, j.out.w - start);
            for (0..n) |i| for (0..j.form.k) |u| {
                const one = patches[i * long + u * c ..][0..c];
                const at = start + i + u * j.form.apart;
                if (at < j.form.pad or at - j.form.pad >= j.in.w) @memset(one, 0) else @memcpy(one, j.in.at(0, at - j.form.pad));
            };
            const to = j.out.x[start * j.out.c ..][0 .. n * j.out.c];
            plain.clear(to, j.out.c, j.bias);
            plain.dots(to.ptr, j.out.c, patches.ptr, long, n, j.matrix.ptr, long, j.out.c, long);
        }
    };
    const job: Job = .{ .in = in, .out = out, .form = form, .matrix = matrix, .bias = bias };
    try w.share((out.w + Job.each - 1) / Job.each, Job.each * k * in.c, &job);
}
/// The numbers of a matrix stored as directions and lengths, one for each of
/// the first dimension (torch.nn.utils.weight_norm).
fn lengths(w: *Worker, f: *const File, shape: *const [3]u64, comptime name: []const u8, args: anytype) Error![]f32 {
    const out = try w.numbers(f, shape, name ++ ".weight_v", args);
    const mark = w.used;
    defer w.used = mark;
    const long = try w.numbers(f, &.{ shape[0], 1, 1 }, name ++ ".weight_g", args);
    evened(out, long);
    return out;
}
fn evened(directions: []f32, long: []const f32) void {
    const each = directions.len / long.len;
    for (long, 0..) |g, i| {
        const row = directions[i * each ..][0..each];
        var sum: f64 = 0;
        for (row) |v| sum += @as(f64, v) * v;
        const by: f32 = if (sum == 0) 0 else @floatCast(g / @sqrt(sum));
        for (row) |*v| v.* *= by;
    }
}

/// PyTorch's ConvTranspose1d whose kernel is twice its stride: every place of
/// the result comes from two of `in`.
fn longer(w: *Worker, f: *const File, in: Map, out: Map, by: usize, level: usize) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const k = 2 * by;
    const matrix = try w.take(by * out.c * 2 * in.c);
    {
        const inside = w.used;
        defer w.used = inside;
        const from = try lengths(w, f, &.{ in.c, out.c, k }, "head.ups.{d}", .{level});
        laid(from, in.c, out.c, by, matrix);
    }
    const bias = try w.numbers(f, &.{out.c}, "head.ups.{d}.bias", .{level});
    try spread(w, in, out, by, matrix, bias);
}
/// [in][out][2 by] as [place][out][before, here][in].
fn laid(from: []const f32, in: usize, out: usize, by: usize, matrix: []f32) void {
    for (0..by) |p| for (0..out) |o| for (0..in) |c| {
        const row = matrix[(p * out + o) * 2 * in ..][0 .. 2 * in];
        row[c] = from[(c * out + o) * 2 * by + by + p];
        row[in + c] = from[(c * out + o) * 2 * by + p];
    };
}
fn spread(w: *Worker, in: Map, out: Map, by: usize, matrix: []const f32, bias: []const f32) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const pairs = try w.map(1, in.w + 1, 2 * in.c);
    for (0..in.w + 1) |t| {
        const to = pairs.at(0, t);
        if (t == 0) @memset(to[0..in.c], 0) else @memcpy(to[0..in.c], in.at(0, t - 1));
        if (t == in.w) @memset(to[in.c..], 0) else @memcpy(to[in.c..], in.at(0, t));
    }
    const all = try w.map(1, in.w + 1, by * out.c);
    try w.dense(pairs, all, matrix, null);
    std.debug.assert(out.w == in.w * by);
    @memcpy(out.x, all.x[by / 2 * out.c ..][0..out.x.len]);
    for (0..out.w) |t| plain.add(out.at(0, t), bias, 1);
}

/// One of the voice's early blocks: a look at the places beside, then a wider
/// row and back.
fn mixed(w: *Worker, f: *const File, x: Map, stage: usize, i: usize) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const c = x.c;
    const y = try w.map(1, x.w, c);
    {
        const inside = w.used;
        defer w.used = inside;
        const seven = try w.numbers(f, &.{ c, 1, 7 }, "backbone.stages.{d}.{d}.dwconv.weight", .{ stage, i });
        const bias = try w.numbers(f, &.{c}, "backbone.stages.{d}.{d}.dwconv.bias", .{ stage, i });
        try apartly(w, x, y, 7, seven, bias);
    }
    try w.layerNorm(f, y, 1e-6, "backbone.stages.{d}.{d}.norm", .{ stage, i });
    const wide = try w.map(1, x.w, 4 * c);
    try w.linear(f, y, wide, true, "backbone.stages.{d}.{d}.pwconv1", .{ stage, i });
    try w.bend(wide.x, .gelu);
    try w.linear(f, wide, y, true, "backbone.stages.{d}.{d}.pwconv2", .{ stage, i });
    const gamma = try w.numbers(f, &.{c}, "backbone.stages.{d}.{d}.gamma", .{ stage, i });
    for (0..x.w) |t| for (x.at(0, t), y.at(0, t), gamma) |*to, v, g| {
        to.* += v * g;
    };
    try w.told();
}

// ── Another rate ────────────────────────────────────────────────────────────

/// The models learned from sound of 16,000 samples a second: what they say
/// above half of that means nothing, and the reference drops it, too.
pub const highest = 8000;

/// Samples at `to` in a second out of samples at `from`, without what is
/// higher than `most` Hz: a windowed sinc. The end of `in` is followed by
/// silence.
pub fn resample(in: []const f32, from: u32, to: u32, most: u32, out: []i16) void {
    const reach = 24;
    const scale = @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(to));
    const cut = @min(1, @min(1 / scale, 2 * @as(f64, @floatFromInt(most)) / @as(f64, @floatFromInt(from)))) * 0.97;
    const wide = reach / cut;
    for (out, 0..) |*o, i| {
        const middle = @as(f64, @floatFromInt(i)) * scale;
        const first: i64 = @intFromFloat(@ceil(middle - wide));
        const last: i64 = @intFromFloat(@floor(middle + wide));
        var sum: f64 = 0;
        var whole: f64 = 0;
        var at = first;
        while (at <= last) : (at += 1) {
            const d = @as(f64, @floatFromInt(at)) - middle;
            const z = std.math.pi * d * cut;
            const sinc = if (@abs(z) < 1e-9) 1 else @sin(z) / z;
            const r = @cos(std.math.pi / 2.0 * d / wide);
            const by = sinc * r * r;
            whole += by;
            if (at >= 0 and at < in.len) sum += by * in[@intCast(at)];
        }
        o.* = @intFromFloat(std.math.clamp(@round(sum / whole * 32767), -32768, 32767));
    }
}

test "frames of sound beside a film" {
    // The reference's own clip: 125 pictures at 25 a second.
    try std.testing.expectEqual(32, framesOf(125, 25));
    try std.testing.expectEqual(7, framesOf(25, 25));
}

test "a longer row of places" {
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: [1 << 16]u8 align(4096) = undefined;
    };
    var w: Worker = .{ .pool = &S.pool, .memory = &S.memory };
    // One channel, stride 2, kernel [1 2 3 4], one place cut off each side.
    var matrix: [4]f32 = undefined;
    laid(&.{ 1, 2, 3, 4 }, 1, 1, 2, &matrix);
    const in = try w.map(1, 3, 1);
    @memcpy(in.x, &[_]f32{ 1, 10, 100 });
    const out = try w.map(1, 6, 1);
    try spread(&w, in, out, 2, &matrix, &.{0.5});
    // Whole: 1 2 3+10 4+20 30+100 40+200 300 400.
    try std.testing.expectEqualSlices(f32, &.{ 2.5, 13.5, 24.5, 130.5, 240.5, 300.5 }, out.x);
}

test "each channel by itself, and lengths" {
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: [1 << 16]u8 align(4096) = undefined;
    };
    var w: Worker = .{ .pool = &S.pool, .memory = &S.memory };
    const in = try w.map(1, 3, 2);
    @memcpy(in.x, &[_]f32{ 1, 10, 2, 20, 3, 30 });
    const out = try w.map(1, 3, 2);
    try apartly(&w, in, out, 3, &.{ 1, 0, 0, 0, 0, 2 }, &.{ 0, 1 });
    // The first sees the place before, the second twice the one after.
    try std.testing.expectEqualSlices(f32, &.{ 0, 41, 1, 61, 2, 1 }, out.x);
    var directions = [_]f32{ 3, 4, 0, 2 };
    evened(&directions, &.{ 10, 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 6), directions[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 8), directions[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), directions[3], 1e-6);
}

test "a tone keeps its height at another rate" {
    var in: [2560]f32 = undefined;
    for (&in, 0..) |*x, i| x.* = @floatCast(0.5 * @sin(2 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / rate));
    var out: [4800]i16 = undefined;
    resample(&in, rate, 48_000, highest, &out);
    for (out[200..4600], 200..) |x, i| {
        const want = 0.5 * 32767 * @sin(2 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / 48_000);
        try std.testing.expectApproxEqAbs(want, @as(f64, @floatFromInt(x)), 40);
    }
}
