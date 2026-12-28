//! VoxCPM2 as something that learns a voice: its files, its adapters, one
//! recording's loss with the way back, and a text spoken with what is learned
//! so far. Its four networks all have the layers of model.sig:
//!
//!   ear       a frame of sound to one row. It does not learn
//!   base      reads the words and the frames so far
//!   residual  goes over the same places again, without knowing where they are
//!   painter   says which way a noisy frame has to go
//!
//! What is between them, a few matrices and a rounding, is worked out here, on
//! the processor, while the networks may be on the card. The way back goes
//! painter, residual, base: each gives the pull on the rows that came in.
//!
//! Two losses for each frame: how far the painter's direction is from the one
//! that leads from noise to the frame, and whether the end is known.
//!
//! After VoxCPM (Apache-2.0, Copyright 2025 OpenBMB, github.com/OpenBMB/VoxCPM):
//! model/voxcpm2.py (`forward`), modules/locdit/unified_cfm.py (`compute_loss`,
//! `solve_euler`), modules/locdit/local_dit_v2.py, training/packers.py
//! (`process_tts_data`, `process_tts_data_with_ref`),
//! modules/layers/scalar_quantization_layer.py and lora.py.
const std = @import("std");
const gen = @import("image_gen");
const card_model = @import("card_model.sig");
const isa_kernels = @import("tts_kokoro").kernels;
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const random = @import("random.sig");
const safetensors = @import("safetensors");
const toBrain = @import("card_kernels.sig").toBrain;
const fromBrain = @import("card_kernels.sig").fromBrain;
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

const Model = model.Model(f32);
const Rows = matrix.Rows(f32);
const Product = matrix.Matrix(f32).Product;
const Name = gen.weights.Name;
const wrong = gen.weights.wrong;
pub const Error = error{NotEnoughMemory} || gen.weights.Error;
/// Of a pass, on the card or not.
pub const PassError = card_model.Error;

/// A frame is four rows of 64 latents, 160 ms.
pub const latents = 64;
pub const parts = 4;
pub const frame = parts * latents;
pub const per_minute = 375;
/// Of one recording: tokens of its text, and frames (40 seconds).
pub const most_letters = 900;
pub const most_frames = 250;
/// Marks of the model, from its tokenizer_config.json.
pub const sound_start = 101;
pub const voice_start = 103;
pub const voice_end = 104;
/// What the base says is rounded to so many steps on each side.
const levels = 9;
const heads = 16;
const groups = 2;
/// What the painter sees of a frame: two rows that lead it, the time, the
/// frame before, the frame.
pub const seen = 3 + 2 * parts;
const now = 3 + parts;
const at_once = 64;

/// A matrix with its bias, that does not learn.
const Dense = struct { w: Rows, bias: []const f32, out: usize, in: usize };

pub const Network = struct {
    pool: *Pool,
    isa: isa_kernels.Isa = .portable,
    base: Model = undefined,
    residual: Model = undefined,
    painter: Model = undefined,
    ear: Model = undefined,
    /// Of the base and the residual, and of the other two.
    wide: usize = 0,
    small: usize = 0,
    words: Rows = undefined,
    known: usize = 0,
    special: []const f32 = &.{},
    hear_in: Dense = undefined,
    hear_out: Dense = undefined,
    round_in: Dense = undefined,
    round_out: Dense = undefined,
    fusion: Dense = undefined,
    base_lead: Dense = undefined,
    residual_lead: Dense = undefined,
    stop_in: Dense = undefined,
    stop_out: Dense = undefined,
    paint_in: Dense = undefined,
    paint_before: Dense = undefined,
    paint_out: Dense = undefined,
    time_in: Dense = undefined,
    time_out: Dense = undefined,
    /// What is always said of the time to the next step: none.
    gap: []f32 = &.{},
    /// The rounding of the base's rows. Without it the loss is smooth, for
    /// the tests.
    rounds: bool = true,
    /// Of the adapters.
    rank: usize = 0,
    ear_line: struct { tokens: []u32 = &.{}, targets: []i32 = &.{}, rows: []f32 = &.{}, sorted: []f32 = &.{}, out: []f32 = &.{} } = .{},

    /// The three that learn, in this order everywhere.
    pub fn three(n: *Network) [3]*Model {
        return .{ &n.base, &n.residual, &n.painter };
    }
    pub fn layerCount(n: *const Network) usize {
        return n.base.layers.len + n.residual.layers.len + n.painter.layers.len;
    }

    // ── The file ────────────────────────────────────────────────────────

    /// model.safetensors, whose bytes stay where they are while it learns.
    /// `factors`: "short_factor" of config.json, one for each pair of a head.
    pub fn fill(n: *Network, memory: *Memory, pool: *Pool, f: *const safetensors.Index, factors: []const f64) Error!void {
        n.* = .{ .pool = pool, .isa = isa_kernels.Isa.detect() };
        const words = try rowsOf(f, "base_lm.embed_tokens.weight", null, null);
        n.words = words.rows;
        n.known = words.n;
        n.wide = words.cols;
        n.small = (try rowsOf(f, "feat_decoder.estimator.in_proj.weight", null, latents)).n;
        if (n.known <= voice_end or n.wide > 8192 or n.small > 8192 or n.wide % 8 != 0 or n.small % 8 != 0) return wrong("base_lm.embed_tokens has the shape {d} by {d}", .{ n.known, n.wide });
        try n.stack(&n.base, memory, f, "base_lm.", n.wide, factors, true);
        try n.stack(&n.residual, memory, f, "residual_lm.", n.wide, factors, false);
        try n.stack(&n.painter, memory, f, "feat_decoder.estimator.decoder.", n.small, factors, true);
        try n.stack(&n.ear, memory, f, "feat_encoder.encoder.", n.small, factors, true);
        n.special = try vectorOf(f, memory, "feat_encoder.special_token", n.small);
        n.hear_in = try dense(f, memory, "feat_encoder.in_proj", n.small, latents);
        n.hear_out = try dense(f, memory, "enc_to_lm_proj", n.wide, n.small);
        n.round_in = try dense(f, memory, "fsq_layer.in_proj", null, n.wide);
        n.round_out = try dense(f, memory, "fsq_layer.out_proj", n.wide, n.round_in.out);
        n.fusion = try dense(f, memory, "fusion_concat_proj", n.wide, 2 * n.wide);
        n.base_lead = try dense(f, memory, "lm_to_dit_proj", n.small, n.wide);
        n.residual_lead = try dense(f, memory, "res_to_dit_proj", n.small, n.wide);
        n.stop_in = try dense(f, memory, "stop_proj", n.wide, n.wide);
        n.stop_out = try dense(f, memory, "stop_head", 2, n.wide);
        n.paint_in = try dense(f, memory, "feat_decoder.estimator.in_proj", n.small, latents);
        n.paint_before = try dense(f, memory, "feat_decoder.estimator.cond_proj", n.small, latents);
        n.paint_out = try dense(f, memory, "feat_decoder.estimator.out_proj", latents, n.small);
        n.time_in = try dense(f, memory, "feat_decoder.estimator.time_mlp.linear_1", n.small, n.small);
        n.time_out = try dense(f, memory, "feat_decoder.estimator.time_mlp.linear_2", n.small, n.small);
        const gap_in = try dense(f, memory, "feat_decoder.estimator.delta_time_mlp.linear_1", n.small, n.small);
        const gap_out = try dense(f, memory, "feat_decoder.estimator.delta_time_mlp.linear_2", n.small, n.small);
        n.gap = try memory.take(f32, n.small);
        const room = try memory.take(f32, 2 * n.small);
        waves(0, room[0..n.small]);
        n.give(&gap_in, room.ptr, n.small, room[n.small..], 1);
        soft(room[n.small..]);
        n.give(&gap_out, room[n.small..].ptr, n.small, n.gap, 1);
        // The ear works from the start on, and always here.
        const l = &n.ear_line;
        const most = (1 + parts) * at_once;
        l.tokens = try memory.take(u32, most);
        l.targets = try memory.take(i32, most);
        l.rows = try memory.take(f32, most * n.small);
        l.sorted = try memory.take(f32, at_once * frame);
        l.out = try memory.take(f32, at_once * n.small);
        n.ear.prepare(memory, most, .on, false, false) catch return error.NotEnoughMemory;
    }
    fn stack(n: *Network, m: *Model, memory: *Memory, f: *const safetensors.Index, comptime prefix: []const u8, width: usize, factors: []const f64, places: bool) Error!void {
        var name: Name = .{};
        var layers: usize = 0;
        while (layers < 1000 and f.view(try name.of(prefix ++ "layers.{d}.input_layernorm.weight", .{layers})) != null) layers += 1;
        if (layers == 0) return wrong("{s} has no layers", .{prefix});
        const queries = (try rowsOf(f, prefix ++ "layers.0.self_attn.q_proj.weight", null, width)).n;
        const inner = (try rowsOf(f, prefix ++ "layers.0.mlp.gate_proj.weight", null, width)).n;
        const head = queries / heads;
        if (queries % heads != 0 or head % 4 != 0 or head != 2 * factors.len) return wrong("{s} has {d} queries, and config.json {d} factors", .{ prefix, queries, factors.len });
        m.* = .{ .pool = n.pool, .shape = .{ .vocab = 1, .width = width, .layers = layers, .heads = heads, .groups = groups, .head = head, .inner = inner, .eps = 1e-5 } };
        m.last = .{ .gain = try vectorOf(f, memory, prefix ++ "norm.weight", width) };
        // Rows come in and go out: no table of words, and no last matrix.
        m.table = .{ .plain = .of(m.last.gain.ptr, width) };
        m.out = m.table;
        m.layers = try memory.take(model.Layer(f32), layers);
        for (m.layers, 0..) |*l, i| {
            l.* = .{};
            l.first = .{ .gain = try vectorOf(f, memory, try name.of(prefix ++ "layers.{d}.input_layernorm.weight", .{i}), width) };
            l.second = .{ .gain = try vectorOf(f, memory, try name.of(prefix ++ "layers.{d}.post_attention_layernorm.weight", .{i}), width) };
            for (l.linear[0..modules], 0..) |*x, k| {
                const size = m.shape.sizeOf(moduleOf(k), false);
                x.* = .{ .out = size[0], .in = size[1], .weight = .{ .plain = (try rowsOf(f, try name.of(prefix ++ "layers.{d}.{s}.{t}.weight", .{ i, partOf(k), moduleOf(k) }), size[0], size[1])).rows } };
            }
        }
        const turns = try memory.take(f64, head / 2);
        // Without places every token is turned by nothing.
        for (turns, factors, 0..) |*x, by, i| x.* = if (places) std.math.pow(f64, 10_000, -@as(f64, @floatFromInt(2 * i)) / @as(f64, @floatFromInt(head))) / by else 0;
        m.turns = turns;
    }

    // ── The adapters ────────────────────────────────────────────────────

    pub const prefixes = [3][]const u8{ "base_lm.", "residual_lm.", "feat_decoder.estimator.decoder." };

    /// As PEFT names them.
    fn nameOf(memory: *Memory, which: usize, layer: usize, k: usize, half: []const u8) Error![]const u8 {
        var room: [160]u8 = undefined;
        const x = std.fmt.bufPrint(&room, "base_model.model.{s}layers.{d}.{s}.{t}.lora_{s}.weight", .{ prefixes[which], layer, partOf(k), moduleOf(k), half }) catch unreachable;
        const out = try memory.take(u8, x.len);
        @memcpy(out, x);
        return out;
    }
    /// New ones for all three networks, which change nothing yet.
    pub fn adapters(n: *Network, memory: *Memory, rank: usize, key: u64, feed_forward: bool) Error!void {
        n.rank = rank;
        const each: usize = if (feed_forward) modules else 4;
        for (n.three(), 0..) |m, which| {
            m.rank = rank;
            m.params = try memory.take(model.Param(f32), 2 * each * m.layers.len);
            var i: usize = 0;
            for (m.layers, 0..) |*l, layer| for (l.linear[0..each], 0..) |*x, k| {
                const top = 1 / @sqrt(@as(f64, @floatFromInt(x.in)));
                const names = [2][]const u8{ try nameOf(memory, which, layer, k, "A"), try nameOf(memory, which, layer, k, "B") };
                try pair(m, memory, i, x, names);
                const own = random.keyOf(key, &.{ which, i });
                for (m.params[i].w, 0..) |*v, at| v.* = @floatCast((random.unit(own, at) * 2 - 1) * top);
                i += 2;
            };
        }
    }
    fn pair(m: *Model, memory: *Memory, i: usize, x: *model.Linear(f32), names: [2][]const u8) Error!void {
        for (names, [_][2]usize{ .{ m.rank, x.in }, .{ x.out, m.rank } }, 0..) |name, size, half| {
            m.params[i + half] = .{ .name = name, .rows = size[0], .cols = size[1], .w = try memory.take(f32, size[0] * size[1]), .g = try memory.take(f32, size[0] * size[1]) };
            if (half == 1) m.params[i + half].group = .second_factor;
        }
        x.a = @intCast(i);
        x.b = @intCast(i + 1);
    }
    /// Those of an earlier run, as they are. The strength is the caller's.
    pub fn finished(n: *Network, memory: *Memory, f: *const safetensors.Index) Error!void {
        var all: usize = 0;
        n.rank = 0;
        for (n.three(), 0..) |m, which| {
            m.params = try memory.take(model.Param(f32), 2 * modules * m.layers.len);
            var i: usize = 0;
            for (m.layers, 0..) |*l, layer| for (l.linear[0..modules], 0..) |*x, k| {
                const names = [2][]const u8{ try nameOf(memory, which, layer, k, "A"), try nameOf(memory, which, layer, k, "B") };
                const down = f.view(names[0]) orelse continue;
                const up = f.view(names[1]) orelse return wrong("{s} is missing", .{names[1]});
                if (n.rank == 0 and down.info.n_dims == 2) n.rank = down.info.shape[0];
                if (n.rank < 1 or n.rank > 256) return wrong("{s} has a rank that is not 1 to 256", .{names[0]});
                m.rank = n.rank;
                try pair(m, memory, i, x, names);
                for ([_]safetensors.TensorView{ down, up }, m.params[i..][0..2]) |t, *q| {
                    if (t.info.n_dims != 2 or t.info.shape[0] != q.rows or t.info.shape[1] != q.cols) return wrong("{s} does not fit the model, or not the other layers' rank", .{q.name});
                    for (q.w, 0..) |*v, at| {
                        v.* = t.floatAt(at) catch return wrong("{s} is of a kind that is not known here", .{q.name});
                        if (!std.math.isFinite(v.*)) return wrong("{s} holds numbers that are none", .{q.name});
                    }
                }
                i += 2;
            };
            if (i == 0) return wrong("it has no adapter for {s}", .{prefixes[which]});
            m.params = m.params[0..i];
            all += i;
        }
        if (all != f.tensors.len) return wrong("{d} of its {d} tensors are adapters of this model", .{ all, f.tensors.len });
    }

    // ── What is between the networks ────────────────────────────────────

    /// y = x of `rows` rows through the matrix and its bias.
    fn give(n: *const Network, d: *const Dense, x: [*]const f32, stride: usize, y: []f32, rows: usize) void {
        const out = y[0 .. rows * d.out];
        for (0..rows) |i| @memcpy(out[i * d.out ..][0..d.out], d.bias);
        (Product{ .rows = rows, .cols = d.out, .depth = d.in, .a = x, .a_stride = stride, .b = d.w, .b_turned = true, .c = out.ptr, .c_stride = d.out }).run(n.isa, n.pool);
    }
    /// dx += the pull on what went in, from that on what came out.
    fn back(n: *const Network, d: *const Dense, dy: []const f32, dx: [*]f32, stride: usize, rows: usize) void {
        (Product{ .rows = rows, .cols = d.in, .depth = d.out, .a = dy.ptr, .a_stride = d.out, .b = d.w, .c = dx, .c_stride = stride }).run(n.isa, n.pool);
    }

    /// One row of the base for each frame of `x`: what the base hears.
    pub fn hear(n: *Network, x: []const f32, out: []f32) PassError!void {
        const l = &n.ear_line;
        const w = n.small;
        var at: usize = 0;
        const count = x.len / frame;
        while (at < count) : (at += at_once) {
            const some: usize = @min(at_once, count - at);
            for (0..some) |i| {
                @memcpy(l.rows[i * w ..][0..w], n.special);
                for (0..parts) |r| @memcpy(l.sorted[(r * some + i) * latents ..][0..latents], x[(at + i) * frame + r * latents ..][0..latents]);
            }
            n.give(&n.hear_in, l.sorted.ptr, latents, l.rows[some * w ..], some * parts);
            const all = some * (1 + parts);
            for (l.targets[0..all], 0..) |*t, i| t.* = if (i < some) 0 else -1;
            const line: model.Line = .{ .tokens = l.tokens[0..all], .segments = &.{.{ .start = 0, .end = @intCast(all) }}, .targets = l.targets[0..all], .vectors = l.rows[0 .. all * w], .beside = some };
            try n.ear.vectors(&line, null, l.out);
            n.give(&n.hear_out, l.out.ptr, w, out[at * n.wide ..], some);
        }
    }
    /// The word's row, as the base reads it.
    fn word(n: *const Network, id: u32, out: []f32) void {
        const from = n.words.part(id, 0, out);
        if (from.ptr != out.ptr) @memcpy(out, from);
    }
    /// The rows that say the time: `t` for each.
    fn time(n: *const Network, t: []const f32, room: []f32, out: []f32) void {
        const w = n.small;
        const a = room[0 .. t.len * w];
        const b = room[t.len * w ..][0 .. t.len * w];
        for (t, 0..) |x, i| waves(x, a[i * w ..][0..w]);
        n.give(&n.time_in, a.ptr, w, b, t.len);
        soft(b);
        n.give(&n.time_out, b.ptr, w, out, t.len);
        for (0..t.len) |i| for (out[i * w ..][0..w], n.gap) |*o, g| {
            o.* += g;
        };
    }
};

fn soft(x: []f32) void {
    for (x) |*v| v.* = v.* / (1 + @exp(-v.*));
}
/// Rounded to bf16.
fn rough(x: f32) f32 {
    return fromBrain(toBrain(x));
}
/// A time as sines and cosines. The model learned with every step of this
/// rounded to bf16, which its sine sees a thousand times larger, so it is done
/// the same way (local_dit_v2.py, SinusoidalPosEmb; as src/sound/brain.sig).
fn waves(t: f32, out: []f32) void {
    const half = out.len / 2;
    const fall: f32 = @floatCast(-(@log(@as(f64, 10_000)) / @as(f64, @floatFromInt(half - 1))));
    const scaled = rough(1000 * rough(t));
    for (0..half) |i| {
        const x = rough(scaled * rough(@exp(rough(rough(@floatFromInt(i)) * fall))));
        out[i] = rough(@sin(x));
        out[half + i] = rough(@cos(x));
    }
}

/// A matrix of the file, which stays where it is.
fn rowsOf(f: *const safetensors.Index, name: []const u8, rows: ?usize, cols: ?usize) Error!struct { rows: Rows, n: usize, cols: usize } {
    const t = f.view(name) orelse return wrong("{s} is not in the file", .{name});
    const s = t.info.shape;
    if (t.info.n_dims != 2 or s[0] == 0 or s[1] == 0 or (rows != null and s[0] != rows.?) or (cols != null and s[1] != cols.?)) return wrong("{s} has the shape {any}", .{ name, s[0..t.info.n_dims] });
    return .{ .n = s[0], .cols = s[1], .rows = .{ .ptr = t.data.ptr, .stride = s[1], .kind = switch (t.info.dtype) {
        .f32 => .real,
        .bf16 => .bf16,
        .f16 => .f16,
        else => return wrong("{s} is of kind {t}, which is not known here", .{ name, t.info.dtype }),
    } } };
}
fn vectorOf(f: *const safetensors.Index, memory: *Memory, name: []const u8, n: usize) Error![]const f32 {
    const t = f.view(name) orelse return wrong("{s} is not in the file", .{name});
    if (t.info.size != n) return wrong("{s} has the shape {any}", .{ name, t.info.shape[0..t.info.n_dims] });
    const out = try memory.take(f32, n);
    for (out, 0..) |*o, i| o.* = t.floatAt(i) catch return wrong("{s} is of a kind that is not known here", .{name});
    return out;
}
fn dense(f: *const safetensors.Index, memory: *Memory, comptime name: []const u8, out: ?usize, in: usize) Error!Dense {
    const w = try rowsOf(f, name ++ ".weight", out, in);
    // (the last one has none)
    const bias = if (f.view(name ++ ".bias") != null) try vectorOf(f, memory, name ++ ".bias", w.n) else try memory.take(f32, w.n);
    return .{ .w = w.rows, .bias = bias, .out = w.n, .in = in };
}
fn partOf(m: usize) []const u8 {
    return if (m < 4) "self_attn" else "mlp";
}
const modules = 7;
fn moduleOf(k: usize) model.Module {
    return @fromBackingInt(@intCast(k));
}

// ── One recording ───────────────────────────────────────────────────────────

pub const Item = struct {
    /// The tokens of its text, without marks.
    letters: []const u32,
    /// [frame][values]: what is to be painted.
    sound: []const f32,
    /// [frame][wide]: the same as the base hears it.
    heard: []const f32,
    /// Another recording as the base hears it, whose voice it is to take, or
    /// nothing: then the voice is in the adapter alone.
    voice: []const f32 = &.{},

    pub fn frames(x: *const Item) usize {
        return x.sound.len / frame;
    }
};
/// Places of the base for so much.
pub fn length(letters: usize, frames: usize, voice: usize) usize {
    return (if (voice > 0) voice + 2 else 0) + letters + 1 + frames;
}

/// Sums over the frames.
pub const Loss = struct {
    flow: f64 = 0,
    stop: f64 = 0,
    frames: usize = 0,
    pub fn sum(l: *const Loss) f64 {
        return l.flow + l.stop;
    }
};

/// The three networks of a pass: `*Model` or `*card_model.Engine`.
pub fn Three(comptime X: type) type {
    return struct { base: *X, residual: *X, painter: *X };
}

pub const Bench = struct {
    n: *Network,
    most: usize,
    frames: usize,
    tokens: []u32,
    zeros: []i32,
    targets: []i32,
    paint_targets: []i32,
    // Of the base's places.
    x: []f32,
    said: []f32,
    d_said: []f32,
    /// What it said, rounded where sound is, and beside it what was heard.
    both: []f32,
    d_both: []f32,
    fused: []f32,
    left: []f32,
    d_left: []f32,
    level: []f32,
    d_level: []f32,
    /// Where sound is: from, count.
    runs: [2][2]usize = undefined,
    run_count: usize = 0,
    // Of the frames.
    dropped: []bool,
    times: []f32,
    noisy: []f32,
    before: []f32,
    wanted: []f32,
    painted: []f32,
    d_painted: []f32,
    way: []f32,
    paint_x: []f32,
    d_paint: []f32,
    stopping: []f32,
    d_stopping: []f32,
    time_room: []f32,
    // Of the pass that runs.
    all: usize = 0,
    count: usize = 0,
    item: *const Item = undefined,
    key: u64 = 0,
    loss: Loss = .{},
    trouble: ?PassError = null,
    /// Instead of what the key gives, for the comparison with PyTorch.
    given: ?Given = null,
    segments: [2][1]model.Segment = undefined,

    pub fn init(n: *Network, memory: *Memory, most: usize, frames: usize) error{NotEnoughMemory}!Bench {
        const w = n.wide;
        const s = n.small;
        const all = @max(most, seen * frames);
        const b: Bench = .{
            .n = n,
            .most = most,
            .frames = frames,
            // (the words of the lines say nothing, and stay 0)
            .tokens = try memory.take(u32, all),
            .zeros = try memory.take(i32, all),
            .targets = try memory.take(i32, most),
            .paint_targets = try memory.take(i32, seen * frames),
            .x = try memory.take(f32, most * w),
            .said = try memory.take(f32, most * w),
            .d_said = try memory.take(f32, most * w),
            .both = try memory.take(f32, most * 2 * w),
            .d_both = try memory.take(f32, most * 2 * w),
            .fused = try memory.take(f32, most * w),
            .left = try memory.take(f32, most * w),
            .d_left = try memory.take(f32, most * w),
            .level = try memory.take(f32, most * n.round_in.out),
            .d_level = try memory.take(f32, most * n.round_in.out),
            .dropped = try memory.take(bool, frames),
            .times = try memory.take(f32, frames),
            .noisy = try memory.take(f32, frames * frame),
            .before = try memory.take(f32, frames * frame),
            .wanted = try memory.take(f32, frames * frame),
            .painted = try memory.take(f32, frames * parts * s),
            .d_painted = try memory.take(f32, frames * parts * s),
            .way = try memory.take(f32, frames * frame),
            .paint_x = try memory.take(f32, seen * frames * s),
            .d_paint = try memory.take(f32, seen * frames * s),
            .stopping = try memory.take(f32, frames * w),
            .d_stopping = try memory.take(f32, frames * w),
            .time_room = try memory.take(f32, 2 * frames * s),
        };
        return b;
    }

    /// A time and a mark for each frame, and noise as `Item.sound`.
    pub const Given = struct { times: []const f32, dropped: []const bool, noise: []const f32 };

    /// The first place that paints a frame.
    fn first(b: *const Bench) usize {
        return b.all - b.count;
    }
    fn wordAt(b: *Bench, place: usize, id: u32) void {
        b.n.word(id, b.x[place * b.n.wide ..][0..b.n.wide]);
    }
    fn soundAt(b: *Bench, place: usize, rows: []const f32) void {
        @memcpy(b.x[place * b.n.wide ..][0..rows.len], rows);
        if (rows.len == 0) return;
        b.runs[b.run_count] = .{ place, rows.len / b.n.wide };
        b.run_count += 1;
    }
    /// [103, the voice, 104,] the text, 101, the sound but its last frame,
    /// after which nothing is asked.
    fn lay(b: *Bench, x: *const Item) void {
        const w = b.n.wide;
        const frames = x.frames();
        const voice = x.voice.len / w;
        const all = length(x.letters.len, frames, voice) - 1;
        std.debug.assert(frames > 0 and all <= b.most and frames <= b.frames and x.heard.len == frames * w);
        b.item = x;
        b.all = all;
        b.count = frames;
        b.run_count = 0;
        var at: usize = 0;
        if (voice > 0) {
            b.wordAt(0, voice_start);
            b.soundAt(1, x.voice);
            b.wordAt(voice + 1, voice_end);
            at = voice + 2;
        }
        for (x.letters) |id| {
            b.wordAt(at, id);
            at += 1;
        }
        b.wordAt(at, sound_start);
        b.soundAt(at + 1, x.heard[0 .. (frames - 1) * w]);
        for (b.targets[0..all], 0..) |*t, i| t.* = if (i < b.first()) -1 else 0;
        for (b.paint_targets[0 .. seen * frames], 0..) |*t, i| t.* = if (i < now * frames) -1 else 0;
        b.segments[0][0] = .{ .start = 0, .end = @intCast(all) };
        b.segments[1][0] = .{ .start = 0, .end = @intCast(seen * frames) };
    }
    fn baseLine(b: *Bench) model.Line {
        return .{ .tokens = b.tokens[0..b.all], .segments = &b.segments[0], .targets = b.zeros[0..b.all], .vectors = b.x[0 .. b.all * b.n.wide] };
    }
    fn residualLine(b: *Bench) model.Line {
        return .{ .tokens = b.tokens[0..b.all], .segments = &b.segments[0], .targets = b.targets[0..b.all], .vectors = b.fused[0 .. b.all * b.n.wide] };
    }
    fn paintLine(b: *Bench) model.Line {
        const n = seen * b.count;
        return .{ .tokens = b.tokens[0..n], .segments = &b.segments[1], .targets = b.paint_targets[0..n], .vectors = b.paint_x[0 .. n * b.n.small], .beside = b.count };
    }

    /// The base has said `said`: what the residual reads.
    fn fuse(b: *Bench) void {
        const n = b.n;
        const w = n.wide;
        for (0..b.all) |t| {
            @memcpy(b.both[t * 2 * w ..][0..w], b.said[t * w ..][0..w]);
            @memset(b.both[t * 2 * w + w ..][0..w], 0);
        }
        for (b.runs[0..b.run_count]) |r| {
            for (r[0]..r[0] + r[1]) |t| @memcpy(b.both[t * 2 * w + w ..][0..w], b.x[t * w ..][0..w]);
            b.round(r[0], r[1]);
        }
        n.give(&n.fusion, b.both.ptr, 2 * w, b.fused, b.all);
    }
    fn round(b: *Bench, at: usize, count: usize) void {
        const n = b.n;
        const w = n.wide;
        const s = n.round_in.out;
        const level = b.level[at * s ..][0 .. count * s];
        n.give(&n.round_in, b.said[at * w ..].ptr, w, level, count);
        // (`d_level` holds the rounded ones until the way back)
        const steps = b.d_level[0 .. count * s];
        for (level, steps) |*x, *y| {
            x.* = std.math.tanh(x.*);
            y.* = if (n.rounds) @round(x.* * levels) / levels else x.*;
        }
        const out = b.left[0 .. count * w];
        n.give(&n.round_out, steps.ptr, s, out, count);
        for (0..count) |i| @memcpy(b.both[(at + i) * 2 * w ..][0..w], out[i * w ..][0..w]);
    }
    /// The pull on `said`, from that on `both`. What is rounded lets it
    /// through as if it were not.
    fn unfuse(b: *Bench) void {
        const n = b.n;
        const w = n.wide;
        for (0..b.all) |t| @memcpy(b.d_said[t * w ..][0..w], b.d_both[t * 2 * w ..][0..w]);
        const s = n.round_in.out;
        for (b.runs[0..b.run_count]) |r| {
            const d = b.d_level[0 .. r[1] * s];
            @memset(d, 0);
            const own = b.d_said[r[0] * w ..][0 .. r[1] * w];
            n.back(&n.round_out, own, d.ptr, s, r[1]);
            for (d, b.level[r[0] * s ..][0..d.len]) |*x, y| x.* *= 1 - y * y;
            @memset(own, 0);
            n.back(&n.round_in, d, own.ptr, w, r[1]);
        }
    }

    /// The residual has said `left`: what the painter sees. `drops`: some
    /// frames are painted without being led, as the guidance needs it.
    fn lead(b: *Bench, drops: bool) void {
        const n = b.n;
        const s = n.small;
        const a = b.count;
        n.give(&n.base_lead, b.both[b.first() * 2 * n.wide ..].ptr, 2 * n.wide, b.paint_x, a);
        n.give(&n.residual_lead, b.left.ptr, n.wide, b.paint_x[a * s ..], a);
        const key = random.mix(b.key, 0);
        for (0..a) |j| {
            b.times[j] = rough(@floatCast(1 / (1 + @exp(0.4 - normal(random.mix(b.key, 1), j)))));
            b.dropped[j] = drops and random.unit(key, j) < 0.1;
            if (b.given) |x| {
                b.times[j] = x.times[j];
                b.dropped[j] = x.dropped[j];
            }
            if (b.dropped[j]) for (0..2) |k| @memset(b.paint_x[(k * a + j) * s ..][0..s], 0);
        }
        n.time(b.times[0..a], b.time_room, b.paint_x[2 * a * s ..]);
        const noise = random.mix(b.key, 2);
        for (0..parts) |r| for (0..a) |j| {
            const to = (r * a + j) * latents;
            const from = b.item.sound[j * frame + r * latents ..][0..latents];
            if (j == 0) @memset(b.before[to..][0..latents], 0) else @memcpy(b.before[to..][0..latents], b.item.sound[(j - 1) * frame + r * latents ..][0..latents]);
            for (from, b.noisy[to..][0..latents], b.wanted[to..][0..latents], 0..) |x, *y, *v, i| {
                const place = j * frame + r * latents + i;
                const z: f32 = if (b.given) |g| g.noise[place] else @floatCast(normal(noise, place));
                y.* = (1 - b.times[j]) * x + b.times[j] * z;
                v.* = z - x;
            }
        };
        n.give(&n.paint_before, b.before.ptr, latents, b.paint_x[3 * a * s ..], parts * a);
        n.give(&n.paint_in, b.noisy.ptr, latents, b.paint_x[now * a * s ..], parts * a);
        // Whether the end is known hangs on what the base said, too.
        n.give(&n.stop_in, b.both[b.first() * 2 * n.wide ..].ptr, 2 * n.wide, b.stopping, a);
    }
    /// The painter has said `painted`. With `learns` also the pull on it, and
    /// on `both` what the ends make of it.
    fn judge(b: *Bench, learns: bool) void {
        const n = b.n;
        const a = b.count;
        const w = n.wide;
        n.give(&n.paint_out, b.painted.ptr, n.small, b.way, parts * a);
        b.loss = .{ .frames = a };
        for (b.way[0 .. a * frame], b.wanted[0 .. a * frame]) |*v, u| {
            const off = @as(f64, v.*) - u;
            b.loss.flow += off * off / frame;
            v.* = @floatCast(2 * off / frame);
        }
        // The ends: SiLU, two numbers, their softmax.
        const h = b.d_stopping[0 .. a * w];
        @memcpy(h, b.stopping[0..h.len]);
        soft(h);
        const two = b.time_room[0 .. 2 * a];
        n.give(&n.stop_out, h.ptr, w, two, a);
        for (0..a) |j| {
            const right: usize = @intFromBool(j + 1 == a);
            const top: f64 = @max(two[2 * j], two[2 * j + 1]);
            const e = [2]f64{ @exp(two[2 * j] - top), @exp(two[2 * j + 1] - top) };
            const all = e[0] + e[1];
            b.loss.stop -= @log(@max(e[right] / all, 1e-300));
            for (e, 0..) |x, k| two[2 * j + k] = @floatCast(x / all - @as(f64, if (k == right) 1 else 0));
        }
        if (!learns) return;
        const d = b.d_painted[0 .. parts * a * n.small];
        @memset(d, 0);
        n.back(&n.paint_out, b.way[0 .. a * frame], d.ptr, n.small, parts * a);
        @memset(h, 0);
        n.back(&n.stop_out, two, h.ptr, w, a);
        for (h, b.stopping[0..h.len]) |*x, y| {
            const g = 1 / (1 + @exp(-y));
            x.* *= g * (1 + y * (1 - g));
        }
        @memset(b.d_both[0 .. b.all * 2 * w], 0);
        n.back(&n.stop_in, h, b.d_both[b.first() * 2 * w ..].ptr, 2 * w, a);
    }
    /// The pulls on what led the painter, from that on what it saw.
    fn unlead(b: *Bench) void {
        const n = b.n;
        const s = n.small;
        const a = b.count;
        for (b.dropped[0..a], 0..) |no, j| if (no) for (0..2) |k| @memset(b.d_paint[(k * a + j) * s ..][0..s], 0);
        n.back(&n.base_lead, b.d_paint[0 .. a * s], b.d_both[b.first() * 2 * n.wide ..].ptr, 2 * n.wide, a);
        @memset(b.d_left[0 .. a * n.wide], 0);
        n.back(&n.residual_lead, b.d_paint[a * s ..][0 .. a * s], b.d_left.ptr, n.wide, a);
    }

    /// The loss of a recording, and with `how` its gradients. The pulls are
    /// those on the sum over its frames, whatever `how.scale` says.
    pub fn pass(b: *Bench, x: anytype, item: *const Item, key: u64, how: ?*const model.Learn) PassError!Loss {
        const Passes = @TypeOf(x);
        const Step = struct {
            b: *Bench,
            x: Passes,
            hows: [3]model.Learn,

            fn afterBase(raw: *anyopaque, _: usize) void {
                const o: *@This() = @ptrCast(@alignCast(raw));
                const own = o.b;
                own.fuse();
                const line = own.residualLine();
                o.x.residual.trainRead(&line, &o.hows[1], &.{ .context = o, .vectors = own.left, .pulls = own.d_left, .weigh = afterResidual }) catch |e| own.fails(e);
                if (own.trouble == null) o.x.residual.pullIn(&line, own.fused) catch |e| own.fails(e);
                if (own.trouble != null) return @memset(own.d_said, 0);
                own.n.back(&own.n.fusion, own.fused[0 .. own.all * own.n.wide], own.d_both.ptr, 2 * own.n.wide, own.all);
                own.unfuse();
            }
            fn afterResidual(raw: *anyopaque, _: usize) void {
                const o: *@This() = @ptrCast(@alignCast(raw));
                const own = o.b;
                own.lead(true);
                const line = own.paintLine();
                o.x.painter.trainRead(&line, &o.hows[2], &.{ .context = o, .vectors = own.painted, .pulls = own.d_painted, .weigh = afterPainter }) catch |e| own.fails(e);
                if (own.trouble == null) o.x.painter.pullIn(&line, own.d_paint) catch |e| own.fails(e);
                if (own.trouble != null) return @memset(own.d_left, 0);
                own.unlead();
            }
            fn afterPainter(raw: *anyopaque, _: usize) void {
                const o: *@This() = @ptrCast(@alignCast(raw));
                o.b.judge(true);
            }
        };
        b.lay(item);
        b.key = key;
        b.trouble = null;
        const line = b.baseLine();
        if (how) |h| {
            var step: Step = .{ .b = b, .x = x, .hows = @splat(h.*) };
            for (&step.hows, 0..) |*o, i| o.key = random.keyOf(h.key, &.{ 60, i });
            // Nested: each network keeps its work until the next one's pull.
            try x.base.trainRead(&line, &step.hows[0], &.{ .context = &step, .vectors = b.said, .pulls = b.d_said, .weigh = Step.afterBase });
            if (b.trouble) |e| return e;
            return b.loss;
        }
        try x.base.vectors(&line, null, b.said);
        b.fuse();
        const second = b.residualLine();
        try x.residual.vectors(&second, null, b.left);
        b.lead(false);
        const third = b.paintLine();
        try x.painter.vectors(&third, null, b.painted);
        b.judge(false);
        return b.loss;
    }
    fn fails(b: *Bench, e: PassError) void {
        if (b.trouble == null) b.trouble = e;
    }
};
/// Bell-shaped, spread 1.
fn normal(key: u64, i: usize) f64 {
    return @sqrt(-2 * @log(1 - random.unit(key, 2 * i))) * @cos(2 * std.math.pi * random.unit(key, 2 * i + 1));
}

// ── A text spoken with what is learned so far ───────────────────────────────

pub const Ask = struct {
    /// As `Item.letters`.
    letters: []const u32,
    seed: u64 = 42,
    steps: usize = 10,
    guidance: f64 = 2,
};
pub const most_steps = 50;
/// The times that the painter is asked for and how far each step goes, every
/// result rounded to bf16 as the model was judged with (unified_cfm.py; as
/// src/sound/brain.sig). Of the first ones it says nothing.
const Steps = struct {
    n: usize,
    silent: usize,
    time: [most_steps]f32 = undefined,
    far: [most_steps]f32 = undefined,

    fn of(n: usize) Steps {
        var span: [most_steps + 1]f32 = undefined;
        const step = -1 / @as(f32, @floatFromInt(n));
        for (span[0 .. n + 1], 0..) |*x, i| {
            const t = rough(if (i < (n + 1) / 2) 1 + step * @as(f32, @floatFromInt(i)) else 0 - step * @as(f32, @floatFromInt(n - i)));
            const c = rough(@cos(rough(std.math.pi / 2.0 * t)));
            x.* = rough(t + rough(rough(c - 1) + t));
        }
        var s: Steps = .{ .n = n, .silent = @max(1, (n + 1) * 4 / 100) };
        var t = span[0];
        var dt = rough(span[0] - span[1]);
        for (0..n) |i| {
            s.time[i] = t;
            s.far[i] = dt;
            t = rough(t - dt);
            if (i + 2 <= n) dt = rough(t - span[i + 2]);
        }
        return s;
    }
};

/// Frames for the text of `ask` in `out`, at most as many as it holds. The
/// base and the residual remember what they read: they need places for the
/// text, its mark and all frames.
pub fn speak(b: *Bench, x: anytype, ask: *const Ask, out: []f32) PassError![]f32 {
    const n = b.n;
    const w = n.wide;
    const start = ask.letters.len + 1;
    const most = out.len / frame;
    std.debug.assert(start <= b.most and b.frames >= 2 and most > 0 and ask.steps >= 1 and ask.steps <= most_steps);
    // The places are counted in the targets' room, which nothing else needs.
    const places: []u32 = @ptrCast(b.targets);
    for (places[0..start], 0..) |*p, i| p.* = @intCast(i);
    b.run_count = 0;
    b.all = start;
    b.segments[0][0] = .{ .start = 0, .end = @intCast(start) };
    for (ask.letters, 0..) |id, i| b.wordAt(i, id);
    b.wordAt(start - 1, sound_start);
    const read = b.baseLine();
    try x.base.read(&read, &.{ .places = places[0..start] });
    try x.base.heard(places[0..start], b.said);
    b.fuse();
    const again = b.residualLine();
    try x.residual.read(&again, &.{ .places = places[0..start] });
    try x.residual.heard(places[start - 1 .. start], b.left);
    std.mem.copyForwards(f32, b.both[0..w], b.both[(start - 1) * 2 * w ..][0..w]);

    const steps = Steps.of(ask.steps);
    var made: usize = 0;
    while (true) {
        const to = out[made * frame ..][0..frame];
        const ends = try paint(b, x, ask, &steps, if (made == 0) &.{} else out[(made - 1) * frame ..][0..frame], made, to);
        made += 1;
        // (never within the first ones)
        if (made == most or (ends and made > 3)) return out[0 .. made * frame];
        // What the frame says to the two that read.
        try n.hear(to, b.x);
        const place = start + made - 1;
        const one: model.Recall = .{ .places = &.{@intCast(place)}, .runs = &.{.{ 0, @intCast(place + 1), 0, 0 }} };
        b.all = 1;
        b.segments[0][0] = .{ .start = 0, .end = 1 };
        b.runs[0] = .{ 0, 1 };
        b.run_count = 1;
        const next = b.baseLine();
        try x.base.read(&next, &one);
        try x.base.heard(&.{0}, b.said);
        b.fuse();
        const after = b.residualLine();
        try x.residual.read(&after, &one);
        try x.residual.heard(&.{0}, b.left);
    }
}
/// One frame, led by the first rows of `both` and `left`. True: the text ends
/// with it.
fn paint(b: *Bench, x: anytype, ask: *const Ask, steps: *const Steps, last: []const f32, made: usize, out: *[frame]f32) PassError!bool {
    const n = b.n;
    const s = n.small;
    const w = n.wide;
    // Led, and beside it not.
    b.count = 2;
    b.segments[1][0] = .{ .start = 0, .end = 2 * seen };
    for (b.paint_targets[0 .. 2 * seen], 0..) |*t, i| t.* = if (i < 2 * now) -1 else 0;
    @memset(b.paint_x[0 .. 4 * s], 0);
    const rows = b.paint_x;
    n.give(&n.base_lead, b.both.ptr, w, rows, 1);
    n.give(&n.residual_lead, b.left.ptr, w, rows[2 * s ..], 1);
    for (0..parts) |r| for (0..2) |k| {
        const to = b.before[(r * 2 + k) * latents ..][0..latents];
        if (last.len == 0) @memset(to, 0) else @memcpy(to, last[r * latents ..][0..latents]);
    };
    n.give(&n.paint_before, b.before.ptr, latents, rows[2 * 3 * s ..], 2 * parts);
    const noise = random.keyOf(ask.seed, &.{ 61, made });
    for (out, 0..) |*o, i| o.* = @floatCast(normal(noise, i));
    const line = b.paintLine();
    for (steps.silent..steps.n) |i| {
        n.time(&@as([2]f32, @splat(steps.time[i])), b.time_room, rows[2 * 2 * s ..]);
        for (0..parts) |r| for (0..2) |k| @memcpy(b.noisy[(r * 2 + k) * latents ..][0..latents], out[r * latents ..][0..latents]);
        n.give(&n.paint_in, b.noisy.ptr, latents, rows[2 * now * s ..], 2 * parts);
        try x.painter.vectors(&line, null, b.painted);
        n.give(&n.paint_out, b.painted.ptr, s, b.way, 2 * parts);
        // As much of what is said without a lead as lies along the other.
        var along: f64 = 0;
        var square: f64 = 1e-8;
        for (0..parts) |r| for (b.way[r * 2 * latents ..][0..latents], b.way[(r * 2 + 1) * latents ..][0..latents]) |led, free| {
            along += @as(f64, led) * free;
            square += @as(f64, free) * free;
        };
        const share = along / square;
        for (0..parts) |r| for (out[r * latents ..][0..latents], b.way[r * 2 * latents ..][0..latents], b.way[(r * 2 + 1) * latents ..][0..latents]) |*o, led, free| {
            const plain = free * share;
            o.* -= @floatCast(steps.far[i] * (plain + ask.guidance * (led - plain)));
        };
    }
    const h = b.stopping[0..w];
    n.give(&n.stop_in, b.both.ptr, w, h, 1);
    soft(h);
    var two: [2]f32 = undefined;
    n.give(&n.stop_out, h.ptr, w, &two, 1);
    for (out) |v| if (!std.math.isFinite(v)) return error.NotANumber;
    return two[1] > two[0];
}

// ── Tests ───────────────────────────────────────────────────────────────────

/// A network of this shape, small and made up, in a safetensors file.
pub const Little = struct {
    pub const wide = 64;
    pub const small = 32;
    pub const known = 120;
    pub const head = 8;
    pub const factors = [head / 2]f64{ 1, 1.25, 1.5, 2 };
    const steps_wide = 24;
    const Entry = struct { []const u8, usize, usize, f32, f32 };
    // (one-dimensional ones have no columns)
    fn layer(comptime width: usize, comptime inner: usize) [9]Entry {
        return .{
            .{ "input_layernorm.weight", width, 0, 0.4, 1 },
            .{ "post_attention_layernorm.weight", width, 0, 0.4, 1 },
            .{ "self_attn.q_proj.weight", heads * head, width, 0.4, 0 },
            .{ "self_attn.k_proj.weight", groups * head, width, 0.4, 0 },
            .{ "self_attn.v_proj.weight", groups * head, width, 0.4, 0 },
            .{ "self_attn.o_proj.weight", width, heads * head, 0.4, 0 },
            .{ "mlp.gate_proj.weight", inner, width, 0.4, 0 },
            .{ "mlp.up_proj.weight", inner, width, 0.4, 0 },
            .{ "mlp.down_proj.weight", width, inner, 0.4, 0 },
        };
    }
    fn both(comptime name: []const u8, comptime out: usize, comptime in: usize) [2]Entry {
        return .{ .{ name ++ ".weight", out, in, 0.5, 0 }, .{ name ++ ".bias", out, 0, 0.3, 0 } };
    }
    fn stack(comptime prefix: []const u8, comptime layers: usize, comptime width: usize, comptime inner: usize) [layers * 9 + 1]Entry {
        var out: [layers * 9 + 1]Entry = undefined;
        for (0..layers) |i| for (layer(width, inner), 0..) |e, k| {
            out[i * 9 + k] = e;
            out[i * 9 + k][0] = std.fmt.comptimePrint("{s}layers.{d}.{s}", .{ prefix, i, e[0] });
        };
        out[layers * 9] = .{ prefix ++ "norm.weight", width, 0, 0.4, 1 };
        return out;
    }
    const estimator = "feat_decoder.estimator.";
    const all = blk: {
        @setEvalBranchQuota(100_000);
        break :blk [_]Entry{
            .{ "base_lm.embed_tokens.weight", known, wide, 0.6, 0 },
            .{ "feat_encoder.special_token", small, 0, 0.6, 0 },
            .{ "stop_head.weight", 2, wide, 0.5, 0 },
        } ++ stack("base_lm.", 2, wide, 96) ++ stack("residual_lm.", 1, wide, 96) ++ stack(estimator ++ "decoder.", 2, small, 64) ++ stack("feat_encoder.encoder.", 1, small, 64) ++
            both("feat_encoder.in_proj", small, latents) ++ both("enc_to_lm_proj", wide, small) ++ both("fsq_layer.in_proj", steps_wide, wide) ++ both("fsq_layer.out_proj", wide, steps_wide) ++
            both("fusion_concat_proj", wide, 2 * wide) ++ both("lm_to_dit_proj", small, wide) ++ both("res_to_dit_proj", small, wide) ++ both("stop_proj", wide, wide) ++
            both(estimator ++ "in_proj", small, latents) ++ both(estimator ++ "cond_proj", small, latents) ++ both(estimator ++ "out_proj", latents, small) ++
            both(estimator ++ "time_mlp.linear_1", small, small) ++ both(estimator ++ "time_mlp.linear_2", small, small) ++ both(estimator ++ "delta_time_mlp.linear_1", small, small) ++ both(estimator ++ "delta_time_mlp.linear_2", small, small);
    };
    const values = blk: {
        @setEvalBranchQuota(100_000);
        var n: usize = 0;
        for (all) |x| n += x[1] * @max(1, x[2]);
        break :blk n;
    };
    const header = 24 << 10;
    pub const bytes = 8 + header + values * 4;

    /// The file, in `room` of `bytes`. The numbers are those of `random`
    /// under the tensor's place in the file as the key.
    pub fn write(room: []align(8) u8) []const u8 {
        const text = room[8..][0..header];
        @memset(text, ' ');
        var w: std.Io.Writer = .fixed(text);
        w.writeAll("{") catch unreachable;
        var at: usize = 0;
        const data = std.mem.bytesAsSlice(f32, room[8 + header ..][0 .. values * 4]);
        for (&all, 0..) |*e, i| {
            const n = e[1] * @max(1, e[2]);
            for (data[at..][0..n], 0..) |*x, k| x.* = @as(f32, @floatCast(random.unit(i, k) - 0.5)) * e[3] + e[4];
            if (i > 0) w.writeAll(",") catch unreachable;
            w.print("\"{s}\":{{\"dtype\":\"F32\",\"shape\":[{d}", .{ e[0], e[1] }) catch unreachable;
            if (e[2] > 0) w.print(",{d}", .{e[2]}) catch unreachable;
            w.print("],\"data_offsets\":[{d},{d}]}}", .{ at * 4, (at + n) * 4 }) catch unreachable;
            at += n;
        }
        w.writeAll("}") catch unreachable;
        std.mem.writeInt(u64, room[0..8], header, .little);
        return room[0..bytes];
    }
    pub const letters = [_]u32{ 7, 99, 12, 12, 3 };
    /// Frames of a made-up recording.
    pub fn sound(key: u64, out: []f32) void {
        for (out, 0..) |*x, i| x.* = @floatCast(normal(key, i));
    }
};

const Trial = struct {
    memory: Memory = .{},
    pool: Pool = .{},
    file: [Little.bytes]u8 align(8) = undefined,
    infos: [256]safetensors.TensorInfo = undefined,
    n: Network = undefined,
    b: Bench = undefined,
    sound: [6 * frame]f32 = undefined,
    heard: [6 * Little.wide]f32 = undefined,

    fn open(o: *Trial, learns: bool) !void {
        o.memory = .{};
        o.pool = .{};
        try o.pool.start(3);
        const index = try safetensors.Index.parse(Little.write(&o.file), &o.infos);
        try o.n.fill(&o.memory, &o.pool, &index, &Little.factors);
        if (learns) {
            try o.n.adapters(&o.memory, 4, 9, true);
            // (from the start both halves learn)
            for (o.n.three(), 0..) |m, k| for (m.params, 0..) |*p, i| if (p.group == .second_factor) for (p.w, 0..) |*v, at| {
                v.* = @floatCast((random.unit(random.mix(k, i), at) - 0.5) * 0.2);
            };
        }
        for (o.n.three()) |m| {
            try m.prepare(&o.memory, 80, .on, learns, false);
            m.renew();
        }
        o.b = try .init(&o.n, &o.memory, 80, 6);
        Little.sound(5, &o.sound);
        try o.n.hear(&o.sound, &o.heard);
    }
    fn close(o: *Trial) void {
        o.pool.stop();
        o.memory.close();
    }
    fn hosts(o: *Trial) Three(Model) {
        return .{ .base = &o.n.base, .residual = &o.n.residual, .painter = &o.n.painter };
    }
    /// Four frames, in the voice of the last two.
    fn item(o: *const Trial) Item {
        return .{ .letters = &Little.letters, .sound = o.sound[0 .. 4 * frame], .heard = o.heard[0 .. 4 * Little.wide], .voice = o.heard[4 * Little.wide ..] };
    }
};

test "speech flow: a recording's order, and what is asked of it" {
    const t = std.testing;
    const S = struct {
        var o: Trial = .{};
    };
    try S.o.open(false);
    defer S.o.close();
    const b = &S.o.b;
    const x = S.o.item();
    b.lay(&x);
    // 103, two frames, 104, five letters, 101, three of the four frames.
    try t.expectEqual(4 + 5 + 1 + 3, b.all);
    try t.expectEqual(9, b.first());
    const w = Little.wide;
    try t.expectEqualSlices(f32, S.o.heard[4 * w ..], b.x[w..][0 .. 2 * w]);
    try t.expectEqualSlices(f32, S.o.heard[0 .. 3 * w], b.x[10 * w ..][0 .. 3 * w]);
    var row: [w]f32 = undefined;
    S.o.n.word(99, &row);
    try t.expectEqualSlices(f32, &row, b.x[5 * w ..][0..w]);
    try t.expect(b.targets[8] == -1 and b.targets[9] == 0 and b.run_count == 2);
    // A frame is heard alone as it is among others.
    var one: [w]f32 = undefined;
    try S.o.n.hear(S.o.sound[2 * frame ..][0..frame], &one);
    for (one, S.o.heard[2 * w ..][0..w]) |a, c| try t.expectApproxEqAbs(a, c, 1e-4);
}
test "speech flow: the loss of passes that learn and that do not" {
    const t = std.testing;
    const S = struct {
        var o: Trial = .{};
    };
    try S.o.open(true);
    defer S.o.close();
    const x = S.o.item();
    const hosts = S.o.hosts();
    // A key under which no frame is painted without its lead.
    const plain = try S.o.b.pass(hosts, &x, 3, null);
    var key: u64 = 3;
    while (for (0..4) |j| {
        if (random.unit(random.mix(key, 0), j) < 0.1) break true;
    } else false) key += 1;
    const same = try S.o.b.pass(hosts, &x, key, null);
    const taught = try S.o.b.pass(hosts, &x, key, &.{ .scale = 1 });
    try t.expect(plain.frames == 4 and plain.flow > 0 and plain.stop > 0);
    try t.expectApproxEqRel(same.flow, taught.flow, 1e-5);
    try t.expectApproxEqRel(same.stop, taught.stop, 1e-5);
}
test "speech flow: a small step against the gradient does what the gradient says" {
    const t = std.testing;
    const S = struct {
        var o: Trial = .{};
    };
    try S.o.open(true);
    defer S.o.close();
    S.o.n.rounds = false;
    const x = S.o.item();
    const hosts = S.o.hosts();
    // Each network's adapters by themselves: a mistake in one way back does
    // not hide behind the others.
    for (S.o.n.three()) |m| {
        for (S.o.n.three()) |k| for (k.params) |*p| @memset(p.g, 0);
        const before = try S.o.b.pass(hosts, &x, 11, &.{ .scale = 1 });
        var square: f64 = 0;
        for (m.params) |*p| for (p.g) |g| {
            square += @as(f64, g) * g;
        };
        try t.expect(square > 1e-8);
        const step = 0.01 / square;
        for (m.params) |*p| for (p.w, p.g) |*v, g| {
            v.* -= @floatCast(step * g);
        };
        m.renew();
        // (with `how` again, so that the same frames lose their lead)
        const after = try S.o.b.pass(hosts, &x, 11, &.{ .scale = 1 });
        try t.expectApproxEqRel(0.01, before.sum() - after.sum(), 0.1);
    }
}
test "speech flow: a text is spoken frame by frame as a whole line would be read" {
    const t = std.testing;
    const S = struct {
        var o: Trial = .{};
        var out: [5 * frame]f32 = undefined;
        var again: [5 * frame]f32 = undefined;
        var rows: [5 * Little.wide]f32 = undefined;
        var left: [Little.wide]f32 = undefined;
    };
    try S.o.open(false);
    defer S.o.close();
    const b = &S.o.b;
    for ([_]*Model{ &S.o.n.base, &S.o.n.residual }) |m| try m.remember(&S.o.memory, 20);
    const ask: Ask = .{ .letters = &Little.letters, .steps = 4 };
    const got = try speak(b, S.o.hosts(), &ask, &S.out);
    try t.expect(got.len % frame == 0 and got.len >= 4 * frame);
    try t.expectEqualSlices(f32, got, try speak(b, S.o.hosts(), &ask, &S.again));
    // What the residual said before the last frame, read in one go.
    const n = got.len / frame;
    @memcpy(&S.left, b.left[0..Little.wide]);
    try S.o.n.hear(got, S.rows[0 .. n * Little.wide]);
    b.lay(&.{ .letters = &Little.letters, .sound = got, .heard = S.rows[0 .. n * Little.wide] });
    const line = b.baseLine();
    try S.o.n.base.vectors(&line, null, b.said);
    b.fuse();
    const second = b.residualLine();
    try S.o.n.residual.vectors(&second, null, b.left);
    for (S.left, b.left[(n - 1) * Little.wide ..][0..Little.wide]) |x, y| try t.expectApproxEqAbs(x, y, 1e-3);
}
test "speech flow: ten steps go the whole way" {
    const s = Steps.of(10);
    try std.testing.expect(s.silent == 1 and s.time[0] == 1);
    try std.testing.expectEqual(@as(f32, 0.953125), s.time[1]);
    var sum: f32 = 0;
    for (s.far[0..10]) |x| sum += x;
    try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 0.01);
}
