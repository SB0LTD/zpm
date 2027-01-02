//! What a GGUF chat model is made of: its shape, its matrices and the few
//! things in which one family differs from another. The matrices stay in the
//! file's own memory.
const std = @import("std");
const exported = @import("model_export");
const gguf = exported.gguf;
const Storage = exported.Storage;
const states = @import("states.sig");
const streams = @import("streams.sig");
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
    turn: enum { neighbours, halves } = .halves,
    /// The files hold q and k with the two halves of each head folded into
    /// neighbours; as they were trained the halves turn together.
    folded: bool = false,
    /// q, k and v lie in one matrix; gate and up do.
    joined: bool = false,
    joined_gate: bool = false,
    /// What a part of a layer gives is normed, not what goes in, and q and k
    /// are over all heads together.
    norms_after: bool = false,
    /// Every so many layers one does not turn its heads.
    still_every: usize = 0,
    /// Scores go no further than a limit, softly.
    capped: bool = false,
    /// The shares of all experts make 1, not those of the chosen; and one
    /// more expert is shared by all tokens.
    shared: bool = false,
    /// Words go in longer, by the root of the width.
    long_words: bool = false,
    /// What bends the gate.
    bend: Bend = .silu,
    /// Every so many layers one sees all; the others see `window` places.
    /// 0: all are the same.
    wide_every: usize = 0,
    /// Files of this family may hold layers made of experts.
    experts: bool = false,
    /// The header may give factors for words, layers and scores.
    scaled: bool = false,
    /// Most layers carry a state in the place of keys and values, and what
    /// the others see goes through a gate. The norm that is called that after
    /// attention stands before the forward part.
    stateful: bool = false,
    /// Several rows stand side by side between the layers and are mixed
    /// before each part (streams.sig); queries find the places they look at
    /// through an index; and the shares of the chosen experts make 1, though
    /// there is a shared one.
    streamed: bool = false,
};
pub const Bend = enum(u32) { silu, gelu };
const families = [_]Family{
    .{ .name = "llama", .turn = .neighbours, .folded = true, .experts = true },
    .{ .name = "qwen2" },
    .{ .name = "qwen3" },
    .{ .name = "qwen3moe", .experts = true },
    .{ .name = "qwen2moe", .experts = true, .shared = true },
    .{ .name = "granite", .turn = .neighbours, .folded = true, .scaled = true },
    .{ .name = "granitemoe", .turn = .neighbours, .folded = true, .experts = true, .scaled = true },
    .{ .name = "smollm3", .turn = .neighbours, .folded = true, .still_every = 4 },
    .{ .name = "olmo2", .norms_after = true },
    .{ .name = "glm4", .turn = .neighbours, .joined_gate = true },
    .{ .name = "phi3", .joined = true, .joined_gate = true },
    .{ .name = "gemma2", .long_words = true, .bend = .gelu, .wide_every = 2, .capped = true },
    .{ .name = "gemma3", .long_words = true, .bend = .gelu, .wide_every = 6 },
    .{ .name = "qwen35", .stateful = true },
    .{ .name = "qwen4exp", .stateful = true, .experts = true, .shared = true, .streamed = true },
};

pub const Matrix = struct {
    type: Type = .f32,
    bytes: []const u8 = "",
    out: usize = 0,
    in: usize = 0,
    /// What adapters add to its products.
    added: []const Added = &.{},
    /// The largest part of its model, and packed so well that it would not
    /// fit a card when it is opened to halves there.
    tight: bool = false,

    pub fn rowBytes(m: *const Matrix) usize {
        return m.bytes.len / m.out;
    }
    pub fn row(m: *const Matrix, i: usize) []const u8 {
        const size = m.rowBytes();
        return m.bytes[i * size ..][0..size];
    }
    /// `count` rows from `first` on, as a matrix.
    pub fn some(m: *const Matrix, first: usize, count: usize) Matrix {
        const size = m.rowBytes();
        return .{ .type = m.type, .bytes = m.bytes[first * size ..][0 .. count * size], .out = count, .in = m.in, .tight = m.tight };
    }
};
/// The largest rank of an adapter.
pub const most_rank = 1024;
/// A pair of small matrices: scale * (x down') up' is added to a product.
pub const Added = struct { adapter: usize, down: Matrix, up: Matrix, scale: f32 };
/// Added to a layer's result; empty when the file has none.
pub const Vector = []const f32;

pub const Layer = struct {
    /// Empty, as `forward_norm`, when only what comes out is normed.
    attention_norm: Vector,
    /// In a stateful family each head has its numbers and then as many more,
    /// the gate of what it sees.
    q: Matrix,
    k: Matrix,
    v: Matrix,
    o: Matrix,
    q_bias: Vector,
    k_bias: Vector,
    v_bias: Vector,
    o_bias: Vector,
    /// As long as a head, or as all together.
    q_norm: Vector,
    k_norm: Vector,
    forward_norm: Vector,
    /// Of all experts one below the other, when there is a router.
    gate: Matrix,
    up: Matrix,
    down: Matrix,
    /// Which experts a token goes to; empty in a plain layer.
    router: Matrix,
    /// The expert that all tokens share, and what says how much of it each
    /// gets; empty when there is none.
    shared_gate: Matrix,
    shared_up: Matrix,
    shared_down: Matrix,
    shared_router: Matrix,
    /// Of what attention and the forward part give, before it is added.
    after_attention: Vector,
    after_forward: Vector,
    /// Of a layer with a state (states.sig), which has no q, k and v; `o` is
    /// its too. Queries, keys and values in one; what gates the output; and
    /// what each value head forgets and learns.
    mixed: Matrix,
    zed: Matrix,
    alpha: Matrix,
    beta: Matrix,
    /// [tap][channel] of the short sum.
    filter: Vector,
    /// For each value head, and the last for each number of a value.
    rate: Vector,
    step: Vector,
    gain: Vector,
    /// In a streamed family, in place of the two norms: what mixes the
    /// streams before attention or the state, and before the experts.
    look_norm: Vector = &.{},
    look_down: Matrix = .{},
    look_up: Matrix = .{},
    work_norm: Vector = &.{},
    work_down: Matrix = .{},
    work_up: Matrix = .{},
    /// The index of a layer that looks back.
    index_q: Matrix = .{},
    index_k: Matrix = .{},
    index_q_norm: Vector = &.{},
    index_k_norm: Vector = &.{},
    /// Of the one layer that looks into the table of word pairs.
    gram_key: Matrix = .{},
    gram_value: Matrix = .{},
    gram_key_norm: Vector = &.{},
    gram_ask_norm: Vector = &.{},
    gram_row_norm: Vector = &.{},
    /// [tap][channel].
    gram_filter: Vector = &.{},
};

/// Whether the matrix of a layer with this name belongs to its experts, when
/// it has any.
pub fn ofExperts(comptime name: []const u8) bool {
    const all = [_][]const u8{ "gate", "up", "down", "router", "shared_gate", "shared_up", "shared_down", "shared_router" };
    return for (all) |x| {
        if (std.mem.eql(u8, x, name)) break true;
    } else false;
}

pub const most_parts = 64;
pub const most_experts = 1024;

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
    /// Radians per place, one for each pair that turns; the rest of a head
    /// stays. The second for layers that see only a window.
    turns: [2][]f64,
    /// The turned pairs also grow by this.
    turn_gain: f64,
    /// Factor of the scores of attention.
    score_scale: f32,
    /// Limits of the scores of attention and of those of tokens; 0: none.
    attention_cap: f32,
    out_cap: f32,
    /// How many places back a layer sees, itself included, if not all.
    window: usize,
    experts: usize,
    /// How many of them a token goes to.
    experts_used: usize,
    /// What `inner` is for one of them.
    expert_inner: usize,
    /// Factors of the words that go in, of what each part of a layer gives,
    /// and of the scores that come out.
    word_gain: f32,
    part_gain: f32,
    out_gain: f32,
    layers: []Layer,
    /// Of the layers with a state.
    delta: states.Shape = .{},
    /// How many layers of its kind stand before each.
    order: []usize = &.{},
    /// Rows side by side between the layers, each as long as `width`, and
    /// the numbers between the two matrices that mix them.
    streams: usize = 1,
    rank: usize = 0,
    /// Before the last matrix, in a streamed family; `norm` goes before.
    end_down: Matrix = .{},
    end_up: Matrix = .{},
    index: streams.Index = .{},
    grams: streams.Grams = .{},
    gram_table: Matrix = .{},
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

    /// Whether a layer sees only `window` places.
    pub fn near(m: *const Model, layer: usize) bool {
        return m.window > 0 and (m.family.wide_every == 0 or (layer + 1) % m.family.wide_every != 0);
    }
    /// Whether a layer carries a state in the place of keys and values.
    pub fn carries(m: *const Model, layer: usize) bool {
        return m.layers[layer].mixed.out > 0;
    }
    pub fn stateful(m: *const Model) bool {
        return m.delta.keys > 0;
    }
    /// Of the layers from `first` up to `end`, those with a state or those
    /// without.
    pub fn countOf(m: *const Model, first: usize, end: usize, carrying: bool) usize {
        var n: usize = 0;
        for (first..end) |i| n += @intFromBool(m.carries(i) == carrying);
        return n;
    }
    /// Numbers of a token between the layers.
    pub fn span(m: *const Model) usize {
        return m.streams * m.width;
    }
    /// Numbers of what belongs to a layer's state beside the table of word
    /// pairs: S and its short sum, or the last keys of the index.
    pub fn ownState(m: *const Model, layer: usize) usize {
        return if (m.carries(layer)) m.delta.size() else m.index.ring();
    }
    /// Numbers of all that a layer carries from token to token in one
    /// conversation: `ownState`, and behind it the rows of the table.
    pub fn stateSize(m: *const Model, layer: usize) usize {
        return m.ownState(layer) + if (layer == m.grams.layer) m.grams.reach() * m.span() else 0;
    }
    /// The same of the layers from `first` up to `end`.
    pub fn statesOf(m: *const Model, first: usize, end: usize) usize {
        var n: usize = 0;
        for (first..end) |i| n += m.stateSize(i);
        return n;
    }
    /// Whether the shares of all experts make 1 and not those of the chosen.
    pub fn sharesOfAll(m: *const Model) bool {
        return m.family.shared and !m.family.streamed;
    }
    /// The longest row that goes into a matrix.
    pub fn widest(m: *const Model) usize {
        return @max(@max(@max(m.span(), m.inner), m.grams.in()), @max(m.heads * m.head, m.delta.out()));
    }
    /// Whether a layer leaves its heads as they are at every place.
    pub fn still(m: *const Model, layer: usize) bool {
        return m.family.still_every > 0 and (layer + 1) % m.family.still_every == 0;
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
    /// `asked`: the longest text it will be used for.
    pub fn read(m: *Model, asked: usize) Error!void {
        m.width = try m.count("embedding_length");
        m.inner = if (m.family.streamed) try m.count("expert_feed_forward_length") else try m.count("feed_forward_length");
        m.heads = try m.count("attention.head_count");
        m.groups = try m.countOr("attention.head_count_kv", m.heads);
        m.head = try m.countOr("attention.key_length", m.width / m.heads);
        m.context = try m.count("context_length");
        var layers = try m.count("block_count");
        // Layers at the end that only guess further tokens are left alone.
        while (m.family.stateful and layers > 1) : (layers -= 1) {
            var b: [64]u8 = undefined;
            if (m.tensor(std.fmt.bufPrint(&b, "blk.{d}.nextn.eh_proj.weight", .{layers - 1}) catch unreachable) == null) break;
        }
        if (m.heads > 1024 or m.heads % m.groups != 0 or m.head % 2 != 0 or m.head > 4096 or layers > 1024) return error.Damaged;
        if (@max(m.width, @max(m.inner, m.heads * m.head)) > @import("rows.sig").most_in) return m.no("its layers are wider than this engine runs", .{});
        if (try m.countOr("attention.value_length", m.head) != m.head) return m.no("its keys and values differ in length", .{});
        m.experts = 0;
        m.experts_used = 0;
        m.expert_inner = 0;
        if (m.own("expert_count")) |k| if ((k.unsigned() orelse 0) != 0) {
            if (!m.family.experts) return m.no("a {s} model made of experts is not run here", .{m.family.name});
            m.experts = try m.count("expert_count");
            m.experts_used = try m.count("expert_used_count");
            m.expert_inner = try m.countOr("expert_feed_forward_length", if (m.family.shared) m.inner / m.experts_used else m.inner);
            if (m.expert_inner > m.inner) return error.Damaged;
            if (m.experts > most_experts or m.experts_used > m.experts) return m.no("it has more than {d} experts", .{most_experts});
        };
        const shared = if (m.family.shared) try m.countOr("expert_shared_feed_forward_length", m.inner) else 0;
        m.inner = @max(m.inner, shared);
        m.window = try m.countOr("attention.sliding_window", if (m.family.wide_every == 2) 4096 else 0);
        if (m.family.norms_after and m.window > 0) return m.no("some of its layers see only a window, which is not known here for {s}", .{m.family.name});
        m.delta = .{};
        if (m.family.stateful) try m.readStates();
        m.streams = 1;
        m.rank = 0;
        m.end_down = .{};
        m.end_up = .{};
        m.index = .{};
        m.grams = .{};
        m.gram_table = .{};
        if (m.family.streamed) try m.readStreams(layers);
        // (For words all places of a picture are the same one.)
        if (m.own("rope.dimension_sections") != null and !m.family.stateful) return m.no("it gives its tokens places in a picture, which is not known here", .{});
        m.attention_cap = if (m.family.capped) @floatCast(m.real("attn_logit_softcapping") orelse 50) else 0;
        m.out_cap = if (m.family.capped) @floatCast(m.real("final_logit_softcapping") orelse 30) else 0;
        // The largest Gemma 2 and Gemma 3 are the ones that differ in this.
        const scaled = if (m.family.wide_every != 0 and layers == @as(usize, if (m.family.wide_every == 2) 46 else 62)) m.width / m.heads else m.head;
        m.score_scale = 1 / @sqrt(@as(f32, @floatFromInt(scaled)));
        m.word_gain = if (m.family.long_words) @sqrt(@as(f32, @floatFromInt(m.width))) else 1;
        m.part_gain = 1;
        m.out_gain = 1;
        if (m.family.scaled) {
            m.word_gain = @floatCast(m.real("embedding_scale") orelse 1);
            m.part_gain = @floatCast(m.real("residual_scale") orelse 1);
            if (m.real("attention.scale")) |x| m.score_scale = @floatCast(x);
            m.out_gain = @floatCast(1 / (m.real("logit_scale") orelse 1));
            if (!std.math.isFinite(m.out_gain)) return error.Damaged;
        }
        m.eps = @floatCast(m.real("attention.layer_norm_rms_epsilon") orelse return m.no("the header lacks attention.layer_norm_rms_epsilon", .{}));

        const words = m.tensor("token_embd.weight") orelse return m.no("the table of words is not in the file", .{});
        m.vocabulary = @intCast(words.info.dims[1]);
        m.words = try m.matrix("token_embd.weight", m.vocabulary, m.width);
        m.norm = try m.vector(if (m.family.streamed) "output_hc_norm.weight" else "output_norm.weight", m.span());
        m.out = if (m.tensor("output.weight") == null) m.words else try m.matrix("output.weight", m.vocabulary, m.width);
        try m.readTurns(asked);
        if (m.family.streamed and 2 * m.turns[0].len > m.index.size) return m.no("the keys of its index are shorter than what turns in them", .{});

        m.layers = m.space.take(Layer, layers) catch return error.NotEnoughMemory;
        m.order = m.space.take(usize, layers) catch return error.NotEnoughMemory;
        var kinds = [2]usize{ 0, 0 };
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        for (m.layers, 0..) |*l, i| {
            var b: [64]u8 = undefined;
            const N = struct {
                fn of(buf: []u8, at: usize, part: []const u8) []const u8 {
                    return with(buf, at, part, "");
                }
                fn with(buf: []u8, at: usize, part: []const u8, end: []const u8) []const u8 {
                    return std.fmt.bufPrint(buf, "blk.{d}.{s}{s}", .{ at, part, end }) catch unreachable;
                }
            };
            const all: Matrix = if (m.family.joined) try m.matrix(N.of(&b, i, "attn_qkv.weight"), wide + 2 * narrow, m.width) else .{};
            const both: Matrix = if (m.family.joined_gate) try m.matrix(N.of(&b, i, "ffn_up.weight"), 2 * m.inner, m.width) else .{};
            const router: Matrix = if (m.experts > 0 and m.tensor(N.of(&b, i, "ffn_gate_inp.weight")) != null) try m.matrix(N.of(&b, i, "ffn_gate_inp.weight"), m.experts, m.width) else .{};
            const inner = if (router.out > 0) m.expert_inner else m.inner;
            const common = m.family.shared and router.out > 0;
            if (router.out > 0 and !common and m.tensor(N.of(&b, i, "ffn_up_shexp.weight")) != null) return m.no("its layers also have experts that all tokens share, which are not known here", .{});
            const end = if (router.out > 0) "_exps.weight" else ".weight";
            const times = @max(1, router.out);
            const carrying = m.family.stateful and m.tensor(N.of(&b, i, "attn_q.weight")) == null;
            m.order[i] = kinds[@intFromBool(carrying)];
            kinds[@intFromBool(carrying)] += 1;
            if (m.family.streamed) {
                l.* = try m.streamedLayer(i, carrying, shared);
                continue;
            }
            const d = m.delta;
            const asks = if (m.family.stateful) 2 * wide else wide;
            l.* = .{
                .attention_norm = if (m.family.norms_after) &.{} else try m.vector(N.of(&b, i, "attn_norm.weight"), m.width),
                .q = if (carrying) .{} else if (m.family.joined) all.some(0, wide) else try m.matrix(N.of(&b, i, "attn_q.weight"), asks, m.width),
                .k = if (carrying) .{} else if (m.family.joined) all.some(wide, narrow) else try m.matrix(N.of(&b, i, "attn_k.weight"), narrow, m.width),
                .v = if (carrying) .{} else if (m.family.joined) all.some(wide + narrow, narrow) else try m.matrix(N.of(&b, i, "attn_v.weight"), narrow, m.width),
                .o = if (carrying) try m.matrix(N.of(&b, i, "ssm_out.weight"), m.width, d.out()) else try m.matrix(N.of(&b, i, "attn_output.weight"), m.width, wide),
                .q_bias = try m.maybe(N.of(&b, i, "attn_q.bias"), asks),
                .k_bias = try m.maybe(N.of(&b, i, "attn_k.bias"), narrow),
                .v_bias = try m.maybe(N.of(&b, i, "attn_v.bias"), narrow),
                .o_bias = try m.maybe(N.of(&b, i, "attn_output.bias"), m.width),
                .q_norm = try m.maybe(N.of(&b, i, "attn_q_norm.weight"), if (m.family.norms_after) wide else m.head),
                .k_norm = try m.maybe(N.of(&b, i, "attn_k_norm.weight"), if (m.family.norms_after) narrow else m.head),
                .forward_norm = if (m.family.norms_after) &.{} else try m.vector(N.of(&b, i, if (m.family.stateful) "post_attention_norm.weight" else "ffn_norm.weight"), m.width),
                .gate = if (m.family.joined_gate) both.some(0, m.inner) else try m.matrix(N.with(&b, i, "ffn_gate", end), times * inner, m.width),
                .up = if (m.family.joined_gate) both.some(m.inner, m.inner) else try m.matrix(N.with(&b, i, "ffn_up", end), times * inner, m.width),
                .down = try m.matrix(N.with(&b, i, "ffn_down", end), times * m.width, inner),
                .router = router,
                .shared_gate = if (common) try m.matrix(N.of(&b, i, "ffn_gate_shexp.weight"), shared, m.width) else .{},
                .shared_up = if (common) try m.matrix(N.of(&b, i, "ffn_up_shexp.weight"), shared, m.width) else .{},
                .shared_down = if (common) try m.matrix(N.of(&b, i, "ffn_down_shexp.weight"), m.width, shared) else .{},
                .shared_router = if (common) try m.matrix(N.of(&b, i, "ffn_gate_inp_shexp.weight"), 1, m.width) else .{},
                .after_attention = if (m.family.stateful) &.{} else try m.maybe(N.of(&b, i, "post_attention_norm.weight"), m.width),
                .after_forward = try m.maybe(N.of(&b, i, "post_ffw_norm.weight"), m.width),
                .mixed = if (carrying) try m.matrix(N.of(&b, i, "attn_qkv.weight"), d.mixed(), m.width) else .{},
                .zed = if (carrying) try m.matrix(N.of(&b, i, "attn_gate.weight"), d.out(), m.width) else .{},
                .alpha = if (carrying) try m.matrix(N.of(&b, i, "ssm_alpha.weight"), d.values, m.width) else .{},
                .beta = if (carrying) try m.matrix(N.of(&b, i, "ssm_beta.weight"), d.values, m.width) else .{},
                .filter = if (carrying) try m.filter(N.of(&b, i, "ssm_conv1d.weight")) else &.{},
                .rate = if (carrying) try m.vector(N.of(&b, i, "ssm_a"), d.values) else &.{},
                .step = if (carrying) try m.vector(N.of(&b, i, "ssm_dt.bias"), d.values) else &.{},
                .gain = if (carrying) try m.vector(N.of(&b, i, "ssm_norm.weight"), d.value) else &.{},
            };
            if ((l.q_norm.len == 0) != (l.k_norm.len == 0)) return error.Damaged;
        }
        // A model all of whose layers look back has no states to care for.
        if (kinds[1] == 0) m.delta = .{};
        if (m.family.streamed and (kinds[0] == 0 or kinds[1] == 0)) return m.no("its layers are all of one kind, which is not known here for {s}", .{m.family.name});
    }
    /// The streams, the index and the table of word pairs of a streamed
    /// family, which has `layers` layers.
    fn readStreams(m: *Model, layers: usize) Error!void {
        m.streams = try m.count("hyper_connection.count");
        m.rank = try m.count("hyper_connection.low_rank");
        if (m.streams < 2 or m.streams > 16 or m.rank > 4096) return m.no("it has {d} streams of {d} numbers between its layers, which is not known here", .{ m.streams, m.rank });
        if (m.span() > @import("rows.sig").most_in) return m.no("its layers are wider than this engine runs", .{});
        if (m.experts == 0) return m.no("it has no experts, which is not known here for {s}", .{m.family.name});
        m.end_down = try m.matrix("output_hc_down.weight", m.rank, m.span());
        m.end_up = try m.matrix("output_hc_up.weight", m.span(), m.rank);

        // How many places make a pool is said for each layer; those that look
        // back have all the same.
        var list = (m.own("attention.compress_ratios") orelse return m.no("the header lacks attention.compress_ratios", .{})).items() orelse return error.Damaged;
        if (list.count < layers) return error.Damaged;
        var pool: usize = 0;
        for (0..layers) |_| {
            const x = std.math.cast(usize, list.nextUnsigned() orelse return error.Damaged) orelse return error.Damaged;
            if (x == 0) continue;
            if (pool != 0 and x != pool) return m.no("its layers index their places in different ways, which is not known here", .{});
            pool = x;
        }
        const top = try m.count("attention.indexer.top_k");
        m.index = .{ .heads = try m.count("attention.indexer.head_count"), .size = try m.count("attention.indexer.key_length"), .pool = pool, .top = if (pool == 0) 0 else top / pool };
        // (The card turns pairs of them with the table of the heads.)
        if (pool == 0 or pool > 16 or top % pool != 0 or m.index.top > 4096 or m.index.heads > 64 or m.index.size > 1024) return m.no("the index of its places has a shape that is not known here", .{});

        // The table. Exactly the kind that is known: pairs and triples.
        const table = m.tensor("per_layer_token_embd.weight") orelse return m.no("the table of word pairs is not in the file", .{});
        var g: streams.Grams = .{
            .each = try m.count("ple.heads_per_ngram"),
            .size = try m.count("embedding_length_per_layer_input"),
            .kernel = try m.count("ple.conv_kernel"),
            .apart = try m.count("ple.ngram_size"),
            .eos = std.math.cast(u32, (m.own("ple.eos_token_id") orelse return m.no("the header lacks ple.eos_token_id", .{})).unsigned() orelse return error.Damaged) orelse return error.Damaged,
        };
        if (g.apart != 3 or 2 * g.each > streams.most_tables or g.kernel > 16 or g.in() > @import("rows.sig").most_in) return m.no("its table of word pairs is of a kind that is not known here", .{});
        g.layer = try m.only("ple.layers");
        if (g.layer >= layers) return error.Damaged;
        try m.numbersOf("ple.layer_multipliers", &g.times);
        try m.numbersOf("ple.head_offsets", g.first[0 .. 2 * g.each]);
        try m.numbersOf("ple.head_vocab_sizes", g.count[0 .. 2 * g.each]);
        const lines = table.info.rows();
        for (g.first[0 .. 2 * g.each], g.count[0 .. 2 * g.each]) |first, some| if (some == 0 or first > lines or some > lines - first) return error.Damaged;
        m.gram_table = try m.matrix("per_layer_token_embd.weight", std.math.cast(usize, lines) orelse return error.Damaged, g.size);
        m.grams = g;
    }
    /// A list in the header that has to hold one number.
    fn only(m: *Model, name: []const u8) Error!usize {
        var one: [1]u64 = undefined;
        try m.numbersOf(name, &one);
        return std.math.cast(usize, one[0]) orelse return error.Damaged;
    }
    fn numbersOf(m: *Model, name: []const u8, to: []u64) Error!void {
        var list = (m.own(name) orelse return m.no("the header lacks {s}", .{name})).items() orelse return error.Damaged;
        if (list.count != to.len) return m.no("the header's {s} has {d} numbers, which is not known here", .{ name, list.count });
        for (to) |*x| x.* = list.nextUnsigned() orelse return error.Damaged;
    }
    fn streamedLayer(m: *Model, i: usize, carrying: bool, shared: usize) Error!Layer {
        const Here = struct {
            m: *Model,
            i: usize,
            b: [64]u8 = undefined,

            fn name(h: *@This(), part: []const u8) []const u8 {
                return std.fmt.bufPrint(&h.b, "blk.{d}.{s}", .{ h.i, part }) catch unreachable;
            }
            fn w(h: *@This(), part: []const u8, out: usize, in: usize) Error!Matrix {
                return h.m.matrix(h.name(part), out, in);
            }
            fn v(h: *@This(), part: []const u8, len: usize) Error!Vector {
                return h.m.vector(h.name(part), len);
            }
            /// All experts one below the other.
            fn e(h: *@This(), part: []const u8, out: usize, in: usize) Error!Matrix {
                var x = try h.w(part, h.m.experts * out, in);
                x.tight = true;
                return x;
            }
        };
        var h: Here = .{ .m = m, .i = i };
        const d = m.delta;
        const x = m.index;
        const wide = m.heads * m.head;
        const narrow = m.groups * m.head;
        const across = m.span();
        const both: Matrix = if (carrying) try h.w("attn_qkv_gate.weight", d.mixed() + d.out(), m.width) else .{};
        // (In this file what is learned stands before what is forgotten.)
        const steers: Matrix = if (carrying) try h.w("ssm_beta_alpha.weight", 2 * d.values, m.width) else .{};
        const gram = i == m.grams.layer;
        return .{
            .attention_norm = &.{},
            .q = if (carrying) .{} else try h.w("attn_q.weight", 2 * wide, m.width),
            .k = if (carrying) .{} else try h.w("attn_k.weight", narrow, m.width),
            .v = if (carrying) .{} else try h.w("attn_v.weight", narrow, m.width),
            .o = if (carrying) try h.w("ssm_out.weight", m.width, d.out()) else try h.w("attn_output.weight", m.width, wide),
            .q_bias = &.{},
            .k_bias = &.{},
            .v_bias = &.{},
            .o_bias = &.{},
            .q_norm = if (carrying) &.{} else try h.v("attn_q_norm.weight", m.head),
            .k_norm = if (carrying) &.{} else try h.v("attn_k_norm.weight", m.head),
            .forward_norm = &.{},
            .gate = try h.e("ffn_gate_exps.weight", m.expert_inner, m.width),
            .up = try h.e("ffn_up_exps.weight", m.expert_inner, m.width),
            .down = try h.e("ffn_down_exps.weight", m.width, m.expert_inner),
            .router = try h.w("ffn_gate_inp.weight", m.experts, m.width),
            .shared_gate = try h.w("ffn_gate_shexp.weight", shared, m.width),
            .shared_up = try h.w("ffn_up_shexp.weight", shared, m.width),
            .shared_down = try h.w("ffn_down_shexp.weight", m.width, shared),
            .shared_router = try h.w("ffn_gate_inp_shexp.weight", 1, m.width),
            .after_attention = &.{},
            .after_forward = &.{},
            .mixed = if (carrying) both.some(0, d.mixed()) else .{},
            .zed = if (carrying) both.some(d.mixed(), d.out()) else .{},
            .beta = if (carrying) steers.some(0, d.values) else .{},
            .alpha = if (carrying) steers.some(d.values, d.values) else .{},
            .filter = if (carrying) try m.filter(h.name("ssm_conv1d.weight")) else &.{},
            .rate = if (carrying) try h.v("ssm_a", d.values) else &.{},
            .step = if (carrying) try h.v("ssm_dt.bias", d.values) else &.{},
            .gain = if (carrying) try h.v("ssm_norm.weight", d.value) else &.{},
            .look_norm = try h.v("hc_attn_norm.weight", across),
            .look_down = try h.w("hc_attn_down_inject.weight", m.rank + m.streams, across),
            .look_up = try h.w("hc_attn_up.weight", across, m.rank),
            .work_norm = try h.v("hc_ffn_norm.weight", across),
            .work_down = try h.w("hc_ffn_down_inject.weight", m.rank + m.streams, across),
            .work_up = try h.w("hc_ffn_up.weight", across, m.rank),
            .index_q = if (carrying) .{} else try h.w("indexer.q_proj.weight", x.heads * x.size, m.width),
            .index_k = if (carrying) .{} else try h.w("indexer.k_proj.weight", x.size, m.width),
            .index_q_norm = if (carrying) &.{} else try h.v("indexer.q_norm.weight", x.size),
            .index_k_norm = if (carrying) &.{} else try h.v("indexer.k_norm.weight", x.size),
            .gram_key = if (gram) try h.w("ple_key.weight", across, m.grams.in()) else .{},
            .gram_value = if (gram) try h.w("ple_value.weight", m.width, m.grams.in()) else .{},
            .gram_key_norm = if (gram) try h.v("ple_norm_key.weight", across) else &.{},
            .gram_ask_norm = if (gram) try h.v("ple_norm_query.weight", across) else &.{},
            .gram_row_norm = if (gram) try h.v("ple_norm_conv.weight", across) else &.{},
            .gram_filter = if (gram) try m.taps(h.name("ple_conv1d.weight"), m.grams.kernel, across) else &.{},
        };
    }
    /// The shape of the layers with a state.
    fn readStates(m: *Model) Error!void {
        const values = try m.count("ssm.time_step_rank");
        const inner = try m.count("ssm.inner_size");
        const s: states.Shape = .{
            .keys = try m.count("ssm.group_count"),
            .key = try m.count("ssm.state_size"),
            .values = values,
            .value = inner / values,
            .kernel = try m.count("ssm.conv_kernel"),
        };
        if (inner % values != 0 or values % s.keys != 0 or values > 1024) return error.Damaged;
        if (s.key > states.most_key or s.value > 4096 or s.kernel > 64 or s.out() > @import("rows.sig").most_in) return m.no("the states of its layers are larger than this engine holds", .{});
        m.delta = s;
    }
    /// The weights of the short sum. The file holds the taps of a channel
    /// together; here the channels of a tap are.
    fn filter(m: *Model, name: []const u8) Error!Vector {
        return m.taps(name, m.delta.kernel, m.delta.mixed());
    }
    fn taps(m: *Model, name: []const u8, kernel: usize, channels: usize) Error!Vector {
        const w = try m.matrix(name, channels, kernel);
        const out = m.space.take(f32, kernel * channels) catch return error.NotEnoughMemory;
        var one: [64]f32 = undefined;
        for (0..channels) |c| {
            exported.quantize.decodeRow(w.type, w.row(c), one[0..kernel]) catch return error.Damaged;
            for (one[0..kernel], 0..) |x, tap| out[tap * channels + c] = x;
        }
        return out;
    }

    /// The speed at which each pair of a head turns, and how a model made for
    /// long texts slows it down.
    fn readTurns(m: *Model, asked: usize) Error!void {
        const turned = try m.countOr("rope.dimension_count", m.head);
        if (turned > m.head or turned % 2 != 0) return error.Damaged;
        const half = turned / 2;
        const base = m.real("rope.freq_base") orelse 10000;
        m.turn_gain = 1;
        for (&m.turns, [2]f64{ base, if (m.family.wide_every > 0) m.real("rope.freq_base_swa") orelse if (m.family.wide_every == 2) base else 10000 else base }) |*all, b| {
            all.* = m.space.take(f64, half) catch return error.NotEnoughMemory;
            for (all.*, 0..) |*t, i| t.* = std.math.pow(f64, b, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(turned)));
        }
        // A family with two kinds of layers stretches only those that see all.
        const both: []const []f64 = if (m.family.wide_every > 0) m.turns[0..1] else &m.turns;
        const made_for = try m.countOr("rope.scaling.original_context_length", m.context);
        const long = @min(asked, m.context) > made_for;
        for ([_][]const u8{ "rope_freqs.weight", if (long) "rope_factors_long.weight" else "rope_factors_short.weight" }) |name| {
            const factors = try m.maybe(name, half);
            if (factors.len == 0) continue;
            for (both) |turns| for (factors, turns) |f, *t| {
                t.* /= f;
            };
            m.turn_gain = m.real("rope.scaling.attn_factor") orelse 1;
            return;
        }
        const kind = if (m.own("rope.scaling.type")) |k| k.str() orelse return error.Damaged else "none";
        const factor = m.real("rope.scaling.factor") orelse m.real("rope.scale_linear") orelse 1;
        if (!(factor > 0)) return error.Damaged;
        if (std.mem.eql(u8, kind, "none") and m.own("rope.scaling.factor") != null) return;
        if (std.mem.eql(u8, kind, "none") or std.mem.eql(u8, kind, "linear")) {
            for (both) |turns| for (turns) |*t| {
                t.* /= factor;
            };
            return;
        }
        return m.no("it stretches its places in the way \"{s}\", which is not known here", .{kind[0..@min(kind.len, 40)]});
    }

    // ── Weights ─────────────────────────────────────────────────────────

    const Found = struct { info: *const gguf.TensorInfo, bytes: []const u8 };
    pub fn tensor(m: *const Model, name: []const u8) ?Found {
        for (m.headers[0..m.part_count], m.parts[0..m.part_count]) |*h, bytes| for (h.tensors) |*t| {
            if (!std.mem.eql(u8, t.name, name)) continue;
            // `gguf.read` made sure that it lies inside the file.
            const size = t.byteSize() catch unreachable;
            return .{ .info = t, .bytes = bytes[@intCast(h.data + t.offset)..][0..@intCast(size)] };
        };
        return null;
    }
    pub fn matrix(m: *Model, name: []const u8, out: usize, in: usize) Error!Matrix {
        const t = m.tensor(name) orelse return m.no("{s} is not in the file", .{name});
        if (t.info.dims[0] != in or t.info.rows() != out) return m.no("{s} does not have the shape its header asks for", .{name});
        switch (t.info.type) {
            .i8, .i16, .i32, .i64, .f64 => return m.no("{s} is stored as {s}, which no model here uses", .{ name, t.info.type.label() }),
            else => {},
        }
        return .{ .type = t.info.type, .bytes = t.bytes, .out = out, .in = in };
    }
    pub fn maybe(m: *Model, name: []const u8, len: usize) Error!Vector {
        return if (m.tensor(name) == null) &.{} else m.vector(name, len);
    }
    fn vector(m: *Model, name: []const u8, len: usize) Error!Vector {
        const t = try m.matrix(name, 1, len);
        const out = m.space.take(f32, len) catch return error.NotEnoughMemory;
        exported.quantize.decodeRow(t.type, t.bytes, out) catch return error.Damaged;
        return out;
    }
};
