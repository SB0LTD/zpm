//! What a GGUF chat model is made of: its shape, its matrices and the few
//! things in which one family differs from another. The matrices stay in the
//! file's own memory.
const std = @import("std");
const exported = @import("model_export");
const gguf = exported.gguf;
const Storage = exported.Storage;
pub const Type = exported.quantize.Type;

pub const Error = error{
    /// Not a model this engine runs; `Model.why` says what is in the way.
    Unsupported,
    /// The file is not what its header promises.
    Damaged,
    NotEnoughMemory,
};

pub const Family = struct {
    name: []const u8,
    /// Which numbers of a head turn together: neighbours, as Llama's files
    /// hold q and k, or the first half with the second.
    turn: enum { neighbours, halves },
};
const families = [_]Family{
    .{ .name = "llama", .turn = .neighbours },
    .{ .name = "qwen2", .turn = .halves },
    .{ .name = "qwen3", .turn = .halves },
};

pub const Matrix = struct {
    type: Type = .f32,
    bytes: []const u8 = "",
    out: usize = 0,
    in: usize = 0,

    pub fn rowBytes(m: *const Matrix) usize {
        return m.bytes.len / m.out;
    }
    pub fn row(m: *const Matrix, i: usize) []const u8 {
        const size = m.rowBytes();
        return m.bytes[i * size ..][0..size];
    }
};
/// Added to a layer's result; empty when the file has none.
pub const Vector = []const f32;

pub const Layer = struct {
    attention_norm: Vector,
    q: Matrix,
    k: Matrix,
    v: Matrix,
    o: Matrix,
    q_bias: Vector,
    k_bias: Vector,
    v_bias: Vector,
    o_bias: Vector,
    q_norm: Vector,
    k_norm: Vector,
    forward_norm: Vector,
    gate: Matrix,
    up: Matrix,
    down: Matrix,
};

pub const most_parts = 64;

pub const Model = struct {
    family: *const Family,
    name: []const u8,
    width: usize,
    inner: usize,
    heads: usize,
    groups: usize,
    /// Numbers of one head.
    head: usize,
    vocabulary: usize,
    /// The longest text it was made for.
    context: usize,
    eps: f32,
    /// Radians per place, one for each pair of a head.
    turns: []f64,
    layers: []Layer,
    words: Matrix,
    norm: Vector,
    out: Matrix,

    headers: [most_parts]gguf.Header = undefined,
    parts: [most_parts][]const u8 = undefined,
    part_count: usize = 0,
    /// Why it cannot be used, in plain words.
    why: []const u8 = "",
    why_buf: [240]u8 = undefined,
    space: *Storage,

    pub fn no(m: *Model, comptime format: []const u8, args: anytype) Error {
        m.why = std.fmt.bufPrint(&m.why_buf, format, args) catch "the model's file has very long names";
        return error.Unsupported;
    }

    /// `first` is the file, or the first of its parts. The bytes stay.
    pub fn open(m: *Model, space: *Storage, first: []const u8) Error!void {
        m.space = space;
        m.part_count = 0;
        m.why = "";
        try m.add(first);
        const name = m.text("general.architecture") orelse return m.no("the file does not say which architecture it is", .{});
        m.family = for (&families) |*f| {
            if (std.mem.eql(u8, f.name, name)) break f;
        } else return m.no("the architecture {s} is not one this engine runs", .{name[0..@min(name.len, 60)]});
        m.name = m.text("general.name") orelse name;
    }
    /// How many files the model says it is cut into.
    pub fn partsWanted(m: *Model) usize {
        return @max(1, m.number("split.count") orelse 1);
    }
    pub fn add(m: *Model, bytes: []const u8) Error!void {
        if (m.part_count == most_parts) return m.no("the model is cut into more than {d} files", .{most_parts});
        m.headers[m.part_count] = gguf.read(bytes, bytes.len, m.space) catch |err| switch (err) {
            error.WorkspaceFull => return error.NotEnoughMemory,
            error.UnknownTensorType => return m.no("the file has weights of a kind that is not known here", .{}),
            error.UnsupportedGgufVersion => return m.no("the file is of a GGUF version that is not read here", .{}),
            error.NotGguf => return m.no("the file is not a GGUF model", .{}),
            else => return error.Damaged,
        };
        m.parts[m.part_count] = bytes;
        m.part_count += 1;
    }

    // ── The header ──────────────────────────────────────────────────────

    pub fn key(m: *const Model, name: []const u8) ?*const gguf.Key {
        return m.headers[0].find(name);
    }
    pub fn text(m: *const Model, name: []const u8) ?[]const u8 {
        return (m.key(name) orelse return null).str();
    }
    pub fn number(m: *const Model, name: []const u8) ?usize {
        return std.math.cast(usize, (m.key(name) orelse return null).unsigned() orelse return null);
    }
    pub fn flag(m: *const Model, name: []const u8) ?bool {
        return (m.number(name) orelse return null) != 0;
    }
    /// A key that carries the architecture's name in front.
    fn own(m: *const Model, name: []const u8) ?*const gguf.Key {
        var b: [160]u8 = undefined;
        return m.key(std.fmt.bufPrint(&b, "{s}.{s}", .{ m.family.name, name }) catch return null);
    }
    fn count(m: *Model, name: []const u8) Error!usize {
        const k = m.own(name) orelse return m.no("the header lacks {s}", .{name});
        const v = k.unsigned() orelse return m.no("the header's {s} differs from layer to layer", .{name});
        if (v == 0 or v > 1 << 24) return error.Damaged;
        return @intCast(v);
    }
    fn countOr(m: *Model, name: []const u8, usual: usize) Error!usize {
        return if (m.own(name) == null) usual else m.count(name);
    }
    fn real(m: *const Model, name: []const u8) ?f64 {
        return (m.own(name) orelse return null).float();
    }

    /// Reads the shape and finds every matrix, once all parts are added.
    pub fn read(m: *Model) Error!void {
        m.width = try m.count("embedding_length");
        m.inner = try m.count("feed_forward_length");
        m.heads = try m.count("attention.head_count");
        m.groups = try m.countOr("attention.head_count_kv", m.heads);
        m.head = try m.countOr("attention.key_length", m.width / m.heads);
        m.context = try m.count("context_length");
        const layers = try m.count("block_count");
        if (m.heads > 1024 or m.heads % m.groups != 0 or m.head % 2 != 0 or m.head > 4096 or layers > 1024) return error.Damaged;
        if (@max(m.width, @max(m.inner, m.heads * m.head)) > @import("rows.sig").most_in) return m.no("its layers are wider than this engine runs", .{});
        if (try m.countOr("attention.value_length", m.head) != m.head) return m.no("its keys and values differ in length", .{});
        if (m.own("expert_count")) |k| if (k.unsigned() orelse 0 != 0) return m.no("models made of experts are not run yet", .{});
        m.eps = @floatCast(m.real("attention.layer_norm_rms_epsilon") orelse return m.no("the header lacks attention.layer_norm_rms_epsilon", .{}));

        const words = m.tensor("token_embd.weight") orelse return m.no("the table of words is not in the file", .{});
        m.vocabulary = @intCast(words.info.dims[1]);
        m.words = try m.matrix("token_embd.weight", m.vocabulary, m.width);
        m.norm = try m.vector("output_norm.weight", m.width);
        m.out = if (m.tensor("output.weight") == null) m.words else try m.matrix("output.weight", m.vocabulary, m.width);
        try m.readTurns();

        m.layers = m.space.take(Layer, layers) catch return error.NotEnoughMemory;
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        for (m.layers, 0..) |*l, i| {
            var b: [64]u8 = undefined;
            const N = struct {
                fn of(buf: []u8, at: usize, part: []const u8) []const u8 {
                    return std.fmt.bufPrint(buf, "blk.{d}.{s}", .{ at, part }) catch unreachable;
                }
            };
            l.* = .{
                .attention_norm = try m.vector(N.of(&b, i, "attn_norm.weight"), m.width),
                .q = try m.matrix(N.of(&b, i, "attn_q.weight"), wide, m.width),
                .k = try m.matrix(N.of(&b, i, "attn_k.weight"), narrow, m.width),
                .v = try m.matrix(N.of(&b, i, "attn_v.weight"), narrow, m.width),
                .o = try m.matrix(N.of(&b, i, "attn_output.weight"), m.width, wide),
                .q_bias = try m.maybe(N.of(&b, i, "attn_q.bias"), wide),
                .k_bias = try m.maybe(N.of(&b, i, "attn_k.bias"), narrow),
                .v_bias = try m.maybe(N.of(&b, i, "attn_v.bias"), narrow),
                .o_bias = try m.maybe(N.of(&b, i, "attn_output.bias"), m.width),
                .q_norm = try m.maybe(N.of(&b, i, "attn_q_norm.weight"), m.head),
                .k_norm = try m.maybe(N.of(&b, i, "attn_k_norm.weight"), m.head),
                .forward_norm = try m.vector(N.of(&b, i, "ffn_norm.weight"), m.width),
                .gate = try m.matrix(N.of(&b, i, "ffn_gate.weight"), m.inner, m.width),
                .up = try m.matrix(N.of(&b, i, "ffn_up.weight"), m.inner, m.width),
                .down = try m.matrix(N.of(&b, i, "ffn_down.weight"), m.width, m.inner),
            };
            if ((l.q_norm.len == 0) != (l.k_norm.len == 0)) return error.Damaged;
        }
    }

    /// The speed at which each pair of a head turns, and how a model made for
    /// long texts slows it down.
    fn readTurns(m: *Model) Error!void {
        const half = m.head / 2;
        if (try m.countOr("rope.dimension_count", m.head) != m.head) return m.no("only a part of each head turns with the place", .{});
        const base = m.real("rope.freq_base") orelse 10000;
        m.turns = m.space.take(f64, half) catch return error.NotEnoughMemory;
        for (m.turns, 0..) |*t, i| t.* = std.math.pow(f64, base, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(m.head)));
        const factors = try m.maybe("rope_freqs.weight", half);
        for (factors, m.turns[0..factors.len]) |f, *t| t.* /= f;
        if (factors.len != 0) return;
        const kind = if (m.own("rope.scaling.type")) |k| k.str() orelse return error.Damaged else "none";
        const factor = m.real("rope.scaling.factor") orelse m.real("rope.scale_linear") orelse 1;
        if (!(factor > 0)) return error.Damaged;
        if (std.mem.eql(u8, kind, "none") and m.own("rope.scaling.factor") != null) return;
        if (std.mem.eql(u8, kind, "none") or std.mem.eql(u8, kind, "linear")) {
            for (m.turns) |*t| t.* /= factor;
            return;
        }
        return m.no("it stretches its places in the way \"{s}\", which is not known here", .{kind[0..@min(kind.len, 40)]});
    }

    // ── Weights ─────────────────────────────────────────────────────────

    const Found = struct { info: *const gguf.TensorInfo, bytes: []const u8 };
    fn tensor(m: *const Model, name: []const u8) ?Found {
        for (m.headers[0..m.part_count], m.parts[0..m.part_count]) |*h, bytes| for (h.tensors) |*t| {
            if (!std.mem.eql(u8, t.name, name)) continue;
            // `gguf.read` made sure that it lies inside the file.
            const size = t.byteSize() catch unreachable;
            return .{ .info = t, .bytes = bytes[@intCast(h.data + t.offset)..][0..@intCast(size)] };
        };
        return null;
    }
    fn matrix(m: *Model, name: []const u8, out: usize, in: usize) Error!Matrix {
        const t = m.tensor(name) orelse return m.no("{s} is not in the file", .{name});
        if (t.info.dims[0] != in or t.info.rows() != out) return m.no("{s} does not have the shape its header asks for", .{name});
        switch (t.info.type) {
            .i8, .i16, .i32, .i64, .f64 => return m.no("{s} is stored as {s}, which no model here uses", .{ name, t.info.type.label() }),
            else => {},
        }
        return .{ .type = t.info.type, .bytes = t.bytes, .out = out, .in = in };
    }
    fn maybe(m: *Model, name: []const u8, len: usize) Error!Vector {
        return if (m.tensor(name) == null) &.{} else m.vector(name, len);
    }
    fn vector(m: *Model, name: []const u8, len: usize) Error!Vector {
        const t = try m.matrix(name, 1, len);
        const out = m.space.take(f32, len) catch return error.NotEnoughMemory;
        exported.quantize.decodeRow(t.type, t.bytes, out) catch return error.Damaged;
        return out;
    }

    /// Bytes of one place in the memory of all layers.
    pub fn placeBytes(m: *const Model) usize {
        return m.layers.len * 2 * m.groups * m.head * @sizeOf(f16);
    }
};
