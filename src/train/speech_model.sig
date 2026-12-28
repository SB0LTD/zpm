//! The network of Chatterbox that turns a text into numbers of sound, as
//! something that learns: its files, its adapters, and the lines that it
//! learns from. Its layers are Llama's, so model.sig and card_model.sig do
//! the work; only what goes in is made here, out of four tables:
//!
//!   the voice    33 rows that are worked out beforehand (`voice_rows`)
//!   intensity    one row
//!   the text     a row for each letter and a row for its place, added
//!   the sound    the start, then number by number, the same way
//!
//! What should come after the start is the first number, after each number
//! the next, and after the last one the end.
//!
//! After Chatterbox's T3 (MIT License, Copyright (c) 2025 Resemble AI:
//! models/t3/t3.py and modules/cond_enc.py): `forward` puts the rows into this
//! order. Its `loss` compares each place with the number that stands there and
//! not with the next one, and learns the letters as well. A network that is
//! asked for the next number, as `inference` does, has to learn the next one:
//! so it is here, and the letters are left out, as nothing asks for them.
const std = @import("std");
const gen = @import("image_gen");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const random = @import("random.sig");
const safetensors = @import("safetensors");
const Memory = @import("memory.sig").Memory;
const Pool = @import("task_pool").Pool;

const Model = model.Model(f32);
const Rows = matrix.Rows(f32);
const Name = gen.weights.Name;
pub const Error = error{NotEnoughMemory} || gen.weights.Error;

/// Rows of a voice before the one for the intensity.
pub const voice_rows = 33;
/// Below it are sounds.
pub const sounds = 6561;
pub const start = 6561;
pub const stop = 6562;
/// Of one recording: letters, and numbers of sound, 25 a second.
pub const most_letters = 900;
pub const most_numbers = 1000;
pub const per_second = 25;
/// Lanes of a head, whatever the size of the network.
const head = 64;
/// Its makers' usual one, which a calm voice speaks with.
pub const usual_intensity = 0.5;

/// Tokens of a line with so much in it.
pub fn length(letters: usize, numbers: usize) usize {
    return voice_rows + 1 + letters + 1 + numbers;
}

pub const Tables = struct {
    width: usize = 0,
    text: Rows = .{ .ptr = undefined, .stride = 0 },
    /// How many letters it knows, and places it has for them.
    letters: usize = 0,
    text_places: Rows = .{ .ptr = undefined, .stride = 0 },
    places: usize = 0,
    said: Rows = .{ .ptr = undefined, .stride = 0 },
    said_places: Rows = .{ .ptr = undefined, .stride = 0 },
    numbers: usize = 0,
    intensity: []const f32 = &.{},

    pub fn both(t: *const Tables, a: *const Rows, b: *const Rows, row: usize, place: usize, out: []f32) void {
        var i: usize = 0;
        while (i < t.width) : (i += 256) {
            var room: [2][256]f32 = undefined;
            const n = @min(256, t.width - i);
            for (out[i..][0..n], a.part(row, i, room[0][0..n]), b.part(place, i, room[1][0..n])) |*o, x, y| o.* = x + y;
        }
    }
};

/// One recording as it is learned.
pub const Item = struct {
    /// `voice_rows` rows.
    voice: []const f32,
    intensity: f32 = usual_intensity,
    letters: []const u16,
    numbers: []const u16,
};
/// Where a line is put together. `line` holds until the next one.
pub const Bench = struct {
    tokens: []u32 = &.{},
    targets: []i32 = &.{},
    vectors: []f32 = &.{},
    segment: [1]model.Segment = undefined,

    pub fn init(memory: *Memory, most: usize, width: usize) error{NotEnoughMemory}!Bench {
        // The words of the line say nothing, and stay 0.
        return .{ .tokens = try memory.take(u32, most), .targets = try memory.take(i32, most), .vectors = try memory.take(f32, most * width) };
    }
    pub fn line(b: *Bench, t: *const Tables, x: *const Item) model.Line {
        const w = t.width;
        const n = length(x.letters.len, x.numbers.len);
        std.debug.assert(x.voice.len == voice_rows * w and n <= b.tokens.len);
        @memset(b.targets[0..n], -1);
        @memcpy(b.vectors[0..x.voice.len], x.voice);
        for (b.vectors[voice_rows * w ..][0..w], t.intensity) |*o, v| o.* = v * x.intensity;
        const letters = voice_rows + 1;
        for (x.letters, 0..) |id, i| t.both(&t.text, &t.text_places, id, i, b.vectors[(letters + i) * w ..][0..w]);
        const first = letters + x.letters.len;
        for (0..x.numbers.len + 1) |i| {
            t.both(&t.said, &t.said_places, if (i == 0) start else x.numbers[i - 1], i, b.vectors[(first + i) * w ..][0..w]);
            b.targets[first + i] = if (i < x.numbers.len) x.numbers[i] else stop;
        }
        b.segment[0] = .{ .start = 0, .end = @intCast(n) };
        return .{ .tokens = b.tokens[0..n], .segments = &b.segment, .targets = b.targets[0..n], .vectors = b.vectors[0 .. n * w] };
    }
};

// ── The files ───────────────────────────────────────────────────────────────

const wrong = gen.weights.wrong;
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
fn partOf(m: usize) []const u8 {
    return if (m < 4) "self_attn" else "mlp";
}
/// So many of `Module` such a layer has, the first ones.
const modules = 7;
fn moduleOf(k: usize) model.Module {
    return @fromBackingInt(@intCast(k));
}

/// t3_cfg.safetensors or t3_mtl23ls_v3.safetensors. The bytes stay where they
/// are while it learns.
pub fn fill(m: *Model, t: *Tables, memory: *Memory, pool: *Pool, f: *const safetensors.Index) Error!void {
    var name: Name = .{};
    const out = try rowsOf(f, "speech_head.weight", null, null);
    const w = out.cols;
    if (w % head != 0 or w > 8192 or out.n <= stop) return wrong("speech_head.weight has the shape {d} by {d}", .{ out.n, w });
    var layers: usize = 0;
    while (layers < 1000 and f.view(try name.of("tfmr.layers.{d}.input_layernorm.weight", .{layers})) != null) layers += 1;
    if (layers == 0) return wrong("it has no layers", .{});
    const inner = (try rowsOf(f, "tfmr.layers.0.mlp.gate_proj.weight", null, w)).n;
    const text = try rowsOf(f, "text_emb.weight", null, w);
    const text_places = try rowsOf(f, "text_pos_emb.emb.weight", null, w);
    const said = try rowsOf(f, "speech_emb.weight", out.n, w);
    const said_places = try rowsOf(f, "speech_pos_emb.emb.weight", null, w);
    if (said_places.n <= most_numbers) return wrong("speech_pos_emb has only {d} places", .{said_places.n});
    t.* = .{ .width = w, .text = text.rows, .letters = text.n, .text_places = text_places.rows, .places = text_places.n, .said = said.rows, .said_places = said_places.rows, .numbers = out.n };
    t.intensity = try vectorOf(f, memory, "cond_enc.emotion_adv_fc.weight", w);

    m.* = .{ .pool = pool, .shape = .{ .vocab = out.n, .width = w, .layers = layers, .heads = w / head, .groups = w / head, .head = head, .inner = inner, .eps = 1e-5 } };
    m.table = .{ .plain = said.rows };
    m.out = .{ .plain = out.rows };
    m.last = .{ .gain = try vectorOf(f, memory, "tfmr.norm.weight", w) };
    m.layers = try memory.take(model.Layer(f32), layers);
    for (m.layers, 0..) |*l, i| {
        l.* = .{};
        l.first = .{ .gain = try vectorOf(f, memory, try name.of("tfmr.layers.{d}.input_layernorm.weight", .{i}), w) };
        l.second = .{ .gain = try vectorOf(f, memory, try name.of("tfmr.layers.{d}.post_attention_layernorm.weight", .{i}), w) };
        for (l.linear[0..modules], 0..) |*x, k| {
            const size = m.shape.sizeOf(moduleOf(k), false);
            x.* = .{ .out = size[0], .in = size[1], .weight = .{ .plain = (try rowsOf(f, try name.of("tfmr.layers.{d}.{s}.{t}.weight", .{ i, partOf(k), moduleOf(k) }), size[0], size[1])).rows } };
        }
    }
    const turns = try memory.take(f64, head / 2);
    for (turns, 0..) |*x, i| x.* = turn(i);
    m.turns = turns;
}
/// Turns of a pair of lanes from one place to the next: those of Llama 3.1,
/// eight times slower beyond 8192 places a turn, as they are below 2048, and
/// in between something of both.
fn turn(pair: usize) f64 {
    const plain = std.math.pow(f64, 500_000, -@as(f64, @floatFromInt(2 * pair)) / head);
    const long = 2 * std.math.pi / plain;
    if (long < 8192.0 / 4.0) return plain;
    if (long > 8192.0) return plain / 8;
    const part = (8192 / long - 1) / (4 - 1);
    return (1 - part) * plain / 8 + part * plain;
}

// ── The adapters ────────────────────────────────────────────────────────────

/// Which matrices get one: those of the attention, and what follows it.
pub const Where = struct { feed_forward: bool = false };

/// As PEFT names the adapters of a model whose layers are under `tfmr`.
fn nameOf(memory: *Memory, layer: usize, k: usize, half: []const u8) Error![]const u8 {
    var room: [120]u8 = undefined;
    const x = std.fmt.bufPrint(&room, "base_model.model.tfmr.layers.{d}.{s}.{t}.lora_{s}.weight", .{ layer, partOf(k), moduleOf(k), half }) catch unreachable;
    const out = try memory.take(u8, x.len);
    @memcpy(out, x);
    return out;
}
/// New ones, which change nothing yet.
pub fn adapters(m: *Model, memory: *Memory, rank: usize, key: u64, where: Where) Error!void {
    m.rank = rank;
    const each: usize = if (where.feed_forward) modules else 4;
    const params = try memory.take(model.Param(f32), 2 * each * m.layers.len);
    var n: usize = 0;
    for (m.layers, 0..) |*l, i| for (l.linear[0..each], 0..) |*x, k| {
        const top = 1 / @sqrt(@as(f64, @floatFromInt(x.in)));
        params[n] = .{ .name = try nameOf(memory, i, k, "A"), .rows = rank, .cols = x.in, .w = try memory.take(f32, rank * x.in), .g = try memory.take(f32, rank * x.in) };
        params[n + 1] = .{ .name = try nameOf(memory, i, k, "B"), .rows = x.out, .cols = rank, .w = try memory.take(f32, x.out * rank), .g = try memory.take(f32, x.out * rank), .group = .second_factor };
        const own = random.mix(key, n);
        for (params[n].w, 0..) |*v, at| v.* = @floatCast((random.unit(own, at) * 2 - 1) * top);
        x.a = @intCast(n);
        x.b = @intCast(n + 1);
        n += 2;
    };
    m.params = params[0..n];
}
/// Those of an earlier run, as they are. The strength is the caller's.
pub fn finished(m: *Model, memory: *Memory, f: *const safetensors.Index) Error!void {
    const params = try memory.take(model.Param(f32), f.tensors.len);
    var n: usize = 0;
    var rank: usize = 0;
    for (m.layers, 0..) |*l, i| for (l.linear[0..modules], 0..) |*x, k| {
        const names = [2][]const u8{ try nameOf(memory, i, k, "A"), try nameOf(memory, i, k, "B") };
        const down = f.view(names[0]) orelse continue;
        const up = f.view(names[1]) orelse return wrong("{s} is missing", .{names[1]});
        if (n == 0 and down.info.n_dims == 2) rank = down.info.shape[0];
        if (rank < 1 or rank > 256) return wrong("{s} has a rank that is not 1 to 256", .{names[0]});
        for ([_]safetensors.TensorView{ down, up }, [_][2]usize{ .{ rank, x.in }, .{ x.out, rank } }, names, 0..) |t, size, name, half| {
            if (t.info.n_dims != 2 or t.info.shape[0] != size[0] or t.info.shape[1] != size[1]) return wrong("{s} does not fit the model, or not the other layers' rank", .{name});
            const q = &params[n + half];
            q.* = .{ .name = name, .rows = size[0], .cols = size[1], .w = try memory.take(f32, size[0] * size[1]), .g = try memory.take(f32, size[0] * size[1]) };
            if (half == 1) q.group = .second_factor;
            for (q.w, 0..) |*v, at| {
                v.* = t.floatAt(at) catch return wrong("{s} is of a kind that is not known here", .{name});
                if (!std.math.isFinite(v.*)) return wrong("{s} holds numbers that are none", .{name});
            }
        }
        x.a = @intCast(n);
        x.b = @intCast(n + 1);
        n += 2;
    };
    if (n == 0 or n != f.tensors.len) return wrong("{d} of its {d} tensors are adapters of this model", .{ n, f.tensors.len });
    m.rank = rank;
    m.params = params[0..n];
}

// ── Tests ───────────────────────────────────────────────────────────────────

/// A network of this shape, small and made up, in a safetensors file.
pub const Little = struct {
    pub const width = 128;
    pub const layers = 2;
    const inner = 192;
    const vocab = 6600;
    const letters = 40;
    const Entry = struct { []const u8, usize, usize, f32, f32 };
    // (one-dimensional ones have no columns)
    const outside = [_]Entry{
        .{ "speech_head.weight", vocab, width, 0.5, 0 },
        .{ "speech_emb.weight", vocab, width, 0.6, 0 },
        .{ "speech_pos_emb.emb.weight", 1004, width, 0.3, 0 },
        .{ "text_emb.weight", letters, width, 0.6, 0 },
        .{ "text_pos_emb.emb.weight", 60, width, 0.3, 0 },
        .{ "cond_enc.emotion_adv_fc.weight", width, 1, 0.5, 0 },
        .{ "tfmr.norm.weight", width, 0, 0.4, 1 },
    };
    const inside = [_]Entry{
        .{ "input_layernorm.weight", width, 0, 0.4, 1 },
        .{ "post_attention_layernorm.weight", width, 0, 0.4, 1 },
        .{ "self_attn.q_proj.weight", width, width, 0.4, 0 },
        .{ "self_attn.k_proj.weight", width, width, 0.4, 0 },
        .{ "self_attn.v_proj.weight", width, width, 0.4, 0 },
        .{ "self_attn.o_proj.weight", width, width, 0.4, 0 },
        .{ "mlp.gate_proj.weight", inner, width, 0.4, 0 },
        .{ "mlp.up_proj.weight", inner, width, 0.4, 0 },
        .{ "mlp.down_proj.weight", width, inner, 0.4, 0 },
    };
    const count = outside.len + layers * inside.len;
    const values = blk: {
        var n: usize = 0;
        for (outside) |x| n += x[1] * @max(1, x[2]);
        for (inside) |x| n += layers * x[1] * @max(1, x[2]);
        break :blk n;
    };
    pub const bytes = 8 + (16 << 10) + values * 4;

    /// The file, in `room` of `bytes`. The numbers are those of `random`
    /// under the tensor's place in the file as the key.
    pub fn write(room: []align(8) u8) []const u8 {
        const files = room[8..][0 .. 16 << 10];
        @memset(files, ' ');
        var w: std.Io.Writer = .fixed(files);
        w.writeAll("{") catch unreachable;
        var at: usize = 0;
        const data = std.mem.bytesAsSlice(f32, room[8 + files.len ..][0 .. values * 4]);
        for (0..count) |i| {
            const layer = (i -| outside.len) / inside.len;
            const e = if (i < outside.len) outside[i] else inside[(i - outside.len) % inside.len];
            const n = e[1] * @max(1, e[2]);
            for (data[at..][0..n], 0..) |*x, k| x.* = @as(f32, @floatCast(random.unit(i, k) - 0.5)) * e[3] + e[4];
            if (i > 0) w.writeAll(",") catch unreachable;
            if (i < outside.len) w.print("\"{s}\"", .{e[0]}) catch unreachable else w.print("\"tfmr.layers.{d}.{s}\"", .{ layer, e[0] }) catch unreachable;
            w.print(":{{\"dtype\":\"F32\",\"shape\":[{d}", .{e[1]}) catch unreachable;
            if (e[2] > 0) w.print(",{d}", .{e[2]}) catch unreachable;
            w.print("],\"data_offsets\":[{d},{d}]}}", .{ at * 4, (at + n) * 4 }) catch unreachable;
            at += n;
        }
        w.writeAll("}") catch unreachable;
        std.mem.writeInt(u64, room[0..8], files.len, .little);
        return room[0 .. 8 + files.len + values * 4];
    }
    pub fn voice(out: *[voice_rows * width]f32) void {
        for (out, 0..) |*x, i| x.* = @floatCast(random.unit(77, i) - 0.5);
    }
    pub const some_letters = [_]u16{ 39, 4, 7, 7, 21, 0 };
    pub const some_numbers = [_]u16{ 6000, 12, 12, 6560, 0, 3001, 77 };
};

test "speech: a line, its places and what it is asked" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
        var file: [Little.bytes]u8 align(8) = undefined;
        var infos: [64]safetensors.TensorInfo = undefined;
        var voice: [voice_rows * Little.width]f32 = undefined;
        var m: Model = undefined;
        var tables: Tables = .{};
    };
    defer S.memory.close();
    const index = try safetensors.Index.parse(Little.write(&S.file), &S.infos);
    try fill(&S.m, &S.tables, &S.memory, &S.pool, &index);
    try t.expect(S.m.shape.heads == 2 and S.m.shape.layers == 2 and S.m.shape.inner == 192 and S.tables.letters == 40);
    Little.voice(&S.voice);
    var b = try Bench.init(&S.memory, 60, Little.width);
    const x = b.line(&S.tables, &.{ .voice = &S.voice, .letters = &Little.some_letters, .numbers = &Little.some_numbers, .intensity = 2 });
    try t.expectEqual(33 + 1 + 6 + 1 + 7, x.tokens.len);
    try t.expectEqual(length(6, 7), x.tokens.len);
    // Nothing is asked before the start; the first number is asked there.
    for (x.targets[0..40]) |k| try t.expectEqual(-1, k);
    try t.expectEqualSlices(i32, &.{ 6000, 12, 12, 6560, 0, 3001, 77, stop }, x.targets[40..]);
    const w = Little.width;
    try t.expectEqual(S.tables.intensity[5] * 2, x.vectors[33 * w + 5]);
    const at = struct {
        fn at(file: *const safetensors.Index, name: []const u8, row: usize, col: usize) f32 {
            return file.view(name).?.floatAt(row * Little.width + col) catch unreachable;
        }
    }.at;
    try t.expectEqual(at(&index, "text_emb.weight", 7, 9) + at(&index, "text_pos_emb.emb.weight", 2, 9), x.vectors[(34 + 2) * w + 9]);
    try t.expectEqual(at(&index, "speech_emb.weight", start, 9) + at(&index, "speech_pos_emb.emb.weight", 0, 9), x.vectors[40 * w + 9]);
    try t.expectEqual(at(&index, "speech_emb.weight", 77, 9) + at(&index, "speech_pos_emb.emb.weight", 7, 9), x.vectors[47 * w + 9]);
}

test "speech: new adapters change nothing, and learn" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
        var file: [Little.bytes]u8 align(8) = undefined;
        var infos: [64]safetensors.TensorInfo = undefined;
        var voice: [voice_rows * Little.width]f32 = undefined;
        var m: Model = undefined;
        var tables: Tables = .{};
    };
    defer S.memory.close();
    try S.pool.start(3);
    defer S.pool.stop();
    const index = try safetensors.Index.parse(Little.write(&S.file), &S.infos);
    try fill(&S.m, &S.tables, &S.memory, &S.pool, &index);
    const m = &S.m;
    try m.prepare(&S.memory, 60, .on, false, false);
    Little.voice(&S.voice);
    var b = try Bench.init(&S.memory, 60, Little.width);
    const x = b.line(&S.tables, &.{ .voice = &S.voice, .letters = &Little.some_letters, .numbers = &Little.some_numbers });
    const bare = try m.loss(&x);
    try adapters(m, &S.memory, 4, 9, .{ .feed_forward = true });
    try t.expectEqual(2 * 7 * 2, m.params.len);
    try t.expectEqualStrings("base_model.model.tfmr.layers.1.mlp.down_proj.lora_B.weight", m.params[27].name);
    try m.prepare(&S.memory, 60, .on, true, false);
    m.renew();
    try t.expectApproxEqAbs(bare, try m.loss(&x), 1e-4);
    // A step against the gradient makes the loss smaller, by about as much as
    // the gradient says.
    _ = try m.train(&x, &.{ .scale = 1 });
    var square: f64 = 0;
    for (m.params) |*p| for (p.g) |g| {
        square += @as(f64, g) * g;
    };
    const step = 0.02 / square;
    for (m.params) |*p| for (p.w, p.g) |*v, g| {
        v.* -= @floatCast(step * g);
    };
    try t.expectApproxEqRel(0.02, bare - try m.loss(&x), 0.1);
}
