//! DFlash-2: a small model that guesses a whole block of tokens in one pass.
//! It is no model of its own: it reads what some layers of the large one were
//! given for each token, and uses the large one's words and last matrix.
//!
//! What a layer keeps of a token, with rms(x) = x / sqrt(mean(x^2) + eps):
//!
//!     g = rms(Wjoin [what went into each of the layers it taps]) * join_norm
//!     k = turned(rms(Wk g) * k_norm);  v = Wv g
//!
//! A pass takes the last token and, for the rest of the block, a token that
//! stands for nothing, at the places from that of the last token on:
//!
//!     h = rms(x) * attention_norm;  c = Wchange h;  h' = conv(h, c, 0)
//!     q, k, v of h', q and k normed and turned
//!     a = softmax(q k' / sqrt(head)) v, over what is kept in a window and
//!         over all of the block
//!     x += conv(Wo a, c, 1)
//!     f = rms(x) * forward_norm;  c = Wchange f;  f' = conv(f, c, 0)
//!     x += conv(Wdown (silu(Wgate f') * Wup f'), c, 1)
//!
//!     conv(z, c, side)[t][i] = the sum over tap 0, 1 of
//!         (base[side][tap][i] + c[t][side][tap][i's group]) * z[t - tap][i]
//!
//! and e = rms(x) * norm. A selector then goes through the 16 likeliest words
//! of each place, in the scores Wout e of the large model's last matrix:
//!
//!     score(s after p) = (Wout e)[s] + sum of before[p] * (Whidden e) * after[s]
//!
//! The scores are those of the matrix alone, WITHOUT the large model's factor
//! and soft limit (0.196 and 20 in Muse-Glimmer). That is what the drafter was
//! made with: `dflash_config` in the config.json of
//! meta-models/Muse-Glimmer-1.5-30B-assistant (f8417c12) and of its NVFP4
//! version (29586efd) names neither `output_multiplier` nor
//! `final_logit_softcapping`, while the large model's own config names both.
//! vLLM (qwen3_dflash2.py), SGLang (dflash_utils.py) and llama.cpp
//! (conversion/qwen.py, models/dflash.cpp) take the two from the drafter's
//! config alone and otherwise use 1 and none. Should a file name them, they
//! are used here as well.
//!
//! The keys and values of the last places are kept as halves in a ring for
//! each conversation, on the card with the model's last layers (dflash_card.sig)
//! or here. They are made as the model reads, which costs about a hundredth of
//! its own work. A pass can guess for several conversations at once.
const std = @import("std");
const exported = @import("model_export");
const page_region = @import("page_region");
const matrix = @import("train").matrix.Matrix(f32);
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const rows_of = @import("rows.sig");
const card = @import("card.sig");
const Cards = @import("cards.sig").Cards;
const decoder = @import("decoder.sig");
const Place = @import("dflash_card.sig").Place;
const tops_there = @import("card_dflash.sig").tops;
const no_word = @import("card_dflash.sig").no_word;
const Matrix = model.Matrix;
const Vector = model.Vector;
const Row = decoder.Row;

pub const most_layers = 16;
const most_taps = 16;
const most_slots = 64;
/// Tokens of a block, and what a pass takes of all blocks together.
const most_block = 64;
const most_rows = @import("dflash_card.sig").most_rows;
/// Answers of one pass, at most.
pub const most_together = 32;
/// Numbers of the selector's codes.
const most_rank = 1024;
/// Further than this no window goes; the scores of a token stand on the
/// stack.
const most_window = 1 << 13;
/// Places of the ring beyond the window: as many guesses can turn out wrong.
const spare_places = 64;
/// Rows that the processor turns into keys and values at once.
const at_once = decoder.batch;

pub const Layer = struct {
    q: Matrix,
    k: Matrix,
    v: Matrix,
    o: Matrix,
    gate: Matrix,
    up: Matrix,
    down: Matrix,
    /// What changes the taps of attention's two sides, and of the forward
    /// part's.
    attention_change: Matrix,
    forward_change: Matrix,
    attention_norm: Vector,
    forward_norm: Vector,
    q_norm: Vector,
    k_norm: Vector,
    /// Side, tap, number.
    attention_base: Vector,
    forward_base: Vector,
};
pub const Net = struct {
    width: usize,
    inner: usize,
    heads: usize,
    groups: usize,
    head: usize,
    block: usize,
    /// Places that a token sees, itself included.
    window: usize,
    /// Taps of the convolution, and numbers that share a change.
    reach: usize,
    cluster: usize,
    rank: usize,
    tops: usize,
    eps: f32,
    /// Factor of the scores of attention.
    scale: f32,
    /// The layers of the large model whose inputs are read.
    taps: []const usize,
    /// The token that stands for nothing.
    blank: u32,
    /// Of the words, and of the scores: a factor and a limit; 0: none.
    word_gain: f32,
    out_gain: f32,
    out_cap: f32,
    /// The limit is for the sum with the selector's part.
    cap_last: bool,
    layers: []const Layer,
    join: Matrix,
    join_norm: Vector,
    norm: Vector,
    hidden: Matrix,
    before: Matrix,
    after: Matrix,

    /// Numbers of a row of changes.
    pub fn changes(n: *const Net) usize {
        return 2 * n.reach * n.width / n.cluster;
    }
};

/// Guesses that somebody wants for an answer.
pub const Wanted = struct {
    slot: usize,
    /// All of the conversation; the model has read all but the last.
    tokens: []const u32,
    /// Where they go, as many as are wanted, and how likely each is among
    /// those that the selector chose from.
    out: []u32,
    shares: []f32,
    found: usize = 0,
};

/// Keep it where it is once it is open.
pub const Drafter = struct {
    file: model.Model = undefined,
    map: ?std.Io.File.MemoryMap = null,
    net: Net = undefined,
    m: *const model.Model = undefined,
    d: *decoder.Decoder = undefined,
    engine: rows_of.Engine = undefined,
    /// Radians per place.
    speeds: []f64 = &.{},
    slot_count: usize = 0,
    slots: [most_slots]Slot = @splat(.{}),
    /// Of the ring.
    places: usize = 0,
    /// Rows of the model's longest pass.
    batch: usize = 0,

    on_card: bool = false,
    there: Place = .{},
    /// Why it is not on a card although it was to be.
    why: []const u8 = "",
    why_room: [400]u8 = undefined,
    /// The card said no in the middle: it guesses no more.
    broken: bool = false,

    body: page_region.Region = .{},
    /// What went into the tapped layers that are not on the drafter's card:
    /// row, tap, number; and of which taps the next pass is to be told.
    away: []f32 = &.{},
    brought: [most_taps]bool = @splat(false),
    /// One row of the model for each token.
    room: []f32 = &.{},
    /// Of a pass that guesses, or of the rows that are fed.
    words: []f32 = &.{},
    turns: [][2]f32 = &.{},
    rows: [most_rows]Row = undefined,
    firsts: [most_rows]u32 = undefined,
    ids: [most_rows * tops_there]u32 = undefined,
    values: [most_rows * tops_there]f32 = undefined,
    codes: []f32 = &.{},

    // Of the processor alone.
    /// Layer, slot, keys then values, group, place.
    memory: []f16 = &.{},
    normed: []f32 = &.{},
    turned: []f32 = &.{},
    fresh: []f32 = &.{},
    change: []f32 = &.{},
    q: []f32 = &.{},
    k: []f32 = &.{},
    v: []f32 = &.{},
    mixed: []f32 = &.{},
    gate: []f32 = &.{},
    up: []f32 = &.{},
    scores: []f32 = &.{},

    /// The places of a conversation whose keys and values are kept.
    pub const Slot = struct {
        first: usize = 0,
        end: usize = 0,

        /// The one at `at` is written. What was guessed there before did not
        /// come true, or another conversation goes on from there; behind a gap
        /// it begins anew.
        fn wrote(s: *Slot, at: usize, places: usize) void {
            if (at < s.first or at > s.end) s.first = at;
            s.end = at + 1;
            s.first = @max(s.first, s.end -| places);
        }
        /// A block was written from `at` on, over the oldest places.
        fn covered(s: *Slot, at: usize, block: usize, places: usize) void {
            s.end = at;
            s.first = @min(at, @max(s.first, (at + block) -| places));
        }
    };

    const family: model.Family = .{ .name = "dflash" };

    /// Whether the GGUF says that it is one. `space` is as before afterwards.
    pub fn isOne(bytes: []const u8, space: *exported.Storage) bool {
        const mark = space.mark();
        defer space.release(mark);
        const header = exported.gguf.read(bytes, bytes.len, space) catch return false;
        const name = (header.find("general.architecture") orelse return false).str() orelse return false;
        return std.mem.eql(u8, name, family.name);
    }

    /// Reads the file: its form and where its matrices lie. `problem` says
    /// what is wrong.
    pub fn open(x: *Drafter, bytes: []const u8, m: *const model.Model, slots: usize, space: *exported.Storage) model.Error!void {
        const f = &x.file;
        f.space = space;
        f.part_count = 0;
        f.why = "";
        f.family = &family;
        try f.add(bytes);
        f.name = f.text("general.name") orelse "DFlash-2";
        x.m = m;
        x.slot_count = slots;
        const n = &x.net;
        n.width = try x.count("embedding_length");
        n.inner = try x.count("feed_forward_length");
        n.heads = try x.count("attention.head_count");
        n.groups = try x.count("attention.head_count_kv");
        n.head = try x.count("attention.key_length");
        n.block = try x.count("block_size");
        n.reach = try x.count("conv_kernel_size");
        n.cluster = try x.count("conv_group_size");
        n.rank = try x.count("selector_rank");
        n.tops = try x.count("selector_top_k");
        n.eps = @floatCast(x.real("attention.layer_norm_rms_epsilon") orelse 1e-5);
        n.scale = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(n.head))));
        n.word_gain = @floatCast(x.real("embedding_scale") orelse 1);
        n.out_gain = @floatCast(x.real("logit_scale") orelse 1);
        n.out_cap = @floatCast(x.real("final_logit_softcapping") orelse 0);
        n.cap_last = (x.real("selector_softcap_after_correction") orelse 0) != 0;
        const layers = try x.count("block_count");
        if (n.width != m.width) return f.no("it was made for a model with rows of {d} numbers, and this one has {d}", .{ n.width, m.width });
        if (layers > most_layers or n.block < 2 or n.block > most_block or n.rank > @min(most_rank, n.width) or n.tops > tops_there) return f.no("it is larger than this engine runs", .{});
        if (n.heads % n.groups != 0 or n.head % 2 != 0 or n.width % n.cluster != 0 or n.reach > n.block or n.heads > 1024 or n.head > 4096) return error.Damaged;
        if (@max(n.inner, n.heads * n.head) > rows_of.most_in) return f.no("its layers are wider than this engine runs", .{});
        const window = (try x.maybeCount("attention.sliding_window")) orelse most_window;
        if (x.key("attention.sliding_window_pattern")) |pattern| if (pattern.items()) |all| {
            var it = all;
            while (it.nextUnsigned()) |near| if (near == 0) return f.no("some of its layers see all of a text, which is not known here", .{});
        };
        // One that sees more only loses what lies far back.
        n.window = @min(window, most_window);
        n.blank = @intCast(f.number("tokenizer.ggml.mask_token_id") orelse return f.no("the header does not say which token stands for nothing", .{}));
        if (n.blank >= m.vocabulary) return error.Damaged;

        const names = x.key("target_layers") orelse return f.no("the header does not say which layers it reads", .{});
        var it = names.items() orelse return error.Damaged;
        if (it.count == 0 or it.count > most_taps) return error.Damaged;
        const taps = space.take(usize, @intCast(it.count)) catch return error.NotEnoughMemory;
        for (taps) |*to| {
            to.* = std.math.cast(usize, it.nextUnsigned() orelse return error.Damaged) orelse return error.Damaged;
            if (to.* >= m.layers.len) return f.no("it reads layer {d}, and the model has {d}", .{ to.*, m.layers.len });
        }
        n.taps = taps;
        if (taps.len * n.width > rows_of.most_in) return f.no("it reads more layers than this engine can give it", .{});

        n.join = try f.matrix("fc.weight", n.width, taps.len * n.width);
        n.join_norm = try x.vector("enc.output_norm.weight", n.width);
        n.norm = try x.vector("output_norm.weight", n.width);
        n.hidden = try f.matrix("selector_hidden.weight", n.rank, n.width);
        n.before = try f.matrix("selector_predecessor.weight", m.vocabulary, n.rank);
        n.after = try f.matrix("selector_successor.weight", m.vocabulary, n.rank);
        const all_layers = space.take(Layer, layers) catch return error.NotEnoughMemory;
        n.layers = all_layers;
        const heads = n.heads * n.head;
        const groups = n.groups * n.head;
        for (all_layers, 0..) |*l, i| l.* = .{
            .q = try x.matrixOf(i, "attn_q.weight", heads, n.width),
            .k = try x.matrixOf(i, "attn_k.weight", groups, n.width),
            .v = try x.matrixOf(i, "attn_v.weight", groups, n.width),
            .o = try x.matrixOf(i, "attn_output.weight", n.width, heads),
            .gate = try x.matrixOf(i, "ffn_gate.weight", n.inner, n.width),
            .up = try x.matrixOf(i, "ffn_up.weight", n.inner, n.width),
            .down = try x.matrixOf(i, "ffn_down.weight", n.width, n.inner),
            .attention_change = try x.matrixOf(i, "attn_conv_proj.weight", n.changes(), n.width),
            .forward_change = try x.matrixOf(i, "ffn_conv_proj.weight", n.changes(), n.width),
            .attention_norm = try x.vectorOf(i, "attn_norm.weight", n.width),
            .forward_norm = try x.vectorOf(i, "ffn_norm.weight", n.width),
            .q_norm = try x.vectorOf(i, "attn_q_norm.weight", n.head),
            .k_norm = try x.vectorOf(i, "attn_k_norm.weight", n.head),
            .attention_base = try x.vectorOf(i, "attn_conv_base", 2 * n.reach * n.width),
            .forward_base = try x.vectorOf(i, "ffn_conv_base", 2 * n.reach * n.width),
        };
        const base = x.real("rope.freq_base") orelse 10000;
        x.speeds = space.take(f64, n.head / 2) catch return error.NotEnoughMemory;
        for (x.speeds, 0..) |*to, i| to.* = std.math.pow(f64, base, -2 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n.head)));
    }
    /// Places of the ring when the model reads so many tokens at once: no two
    /// of them may go to the same.
    fn roundFor(x: *Drafter, batch: usize) void {
        x.places = std.mem.alignForward(usize, @max(x.net.window + @max(spare_places, x.net.block), batch), 128);
    }
    pub fn problem(x: *const Drafter) []const u8 {
        return if (x.file.why.len > 0) x.file.why else "it is damaged or not complete";
    }
    fn key(x: *const Drafter, name: []const u8) ?*const exported.gguf.Key {
        var b: [160]u8 = undefined;
        return x.file.key(std.fmt.bufPrint(&b, "{s}.{s}", .{ family.name, name }) catch return null);
    }
    fn maybeCount(x: *Drafter, name: []const u8) model.Error!?usize {
        const its = x.key(name) orelse return null;
        const v = its.unsigned() orelse return x.file.no("the header's {s} differs from layer to layer", .{name});
        if (v == 0 or v > 1 << 24) return error.Damaged;
        return @intCast(v);
    }
    fn count(x: *Drafter, name: []const u8) model.Error!usize {
        return try x.maybeCount(name) orelse return x.file.no("the header lacks {s}", .{name});
    }
    fn real(x: *const Drafter, name: []const u8) ?f64 {
        return (x.key(name) orelse return null).float();
    }
    fn matrixOf(x: *Drafter, layer: usize, name: []const u8, out: usize, in: usize) model.Error!Matrix {
        var b: [80]u8 = undefined;
        return x.file.matrix(std.fmt.bufPrint(&b, "blk.{d}.{s}", .{ layer, name }) catch unreachable, out, in);
    }
    fn vectorOf(x: *Drafter, layer: usize, name: []const u8, len: usize) model.Error!Vector {
        var b: [80]u8 = undefined;
        return x.vector(std.fmt.bufPrint(&b, "blk.{d}.{s}", .{ layer, name }) catch unreachable, len);
    }
    /// All numbers of a tensor, however many sides it has.
    fn vector(x: *Drafter, name: []const u8, len: usize) model.Error!Vector {
        const f = &x.file;
        const t = f.tensor(name) orelse return f.no("{s} is not in the file", .{name});
        var all: usize = 1;
        for (t.info.dims[0..t.info.n_dims]) |side| all = std.math.mul(usize, all, std.math.cast(usize, side) orelse return error.Damaged) catch return error.Damaged;
        if (all != len) return f.no("{s} does not have the shape its header asks for", .{name});
        const out = f.space.take(f32, len) catch return error.NotEnoughMemory;
        exported.quantize.decodeRow(t.info.type, t.bytes, out) catch return error.Damaged;
        return out;
    }

    /// Halves of one group, and bytes of it and of all that a layer keeps of a
    /// conversation.
    fn groupHalves(x: *const Drafter) usize {
        return x.places * x.net.head;
    }
    pub fn groupBytes(x: *const Drafter) usize {
        return 2 * x.groupHalves();
    }
    pub fn slotBytes(x: *const Drafter) usize {
        return 2 * x.net.groups * x.groupBytes();
    }
    /// Bytes that are to be left on a card for it, when the model reads so
    /// many tokens at once; 0: the card can not run it.
    pub fn aside(x: *Drafter, batch: usize) u64 {
        x.roundFor(batch);
        // (and something for the program and what the driver rounds)
        return if (Place.knows(x)) Place.bytesFor(x, batch) + (32 << 20) else 0;
    }

    /// Finds its place, once the model has its own: with its last layers if
    /// `wanted` and there is room, and else here. `d` is open, or will be
    /// before anything is read.
    pub fn settle(x: *Drafter, d: *decoder.Decoder, cards: *Cards, pool: *Pool, batch: usize, wanted: bool, exact: bool) error{NotEnoughMemory}!void {
        x.d = d;
        x.batch = batch;
        x.on_card = false;
        x.why = "";
        x.roundFor(batch);
        if (wanted and cards.m != null) {
            const part = &cards.parts[cards.count - 1];
            x.roundFor(@max(batch, part.batch));
            if (cards.each_layer) {
                x.why = "the cards have a piece of every layer each";
            } else if (!Place.knows(x)) {
                x.why = "its form is not one the kernels know";
            } else if (x.there.open(x, part)) |_| {
                x.on_card = true;
                x.batch = @max(batch, part.batch);
            } else |err| x.why = if (err == error.CardFull) "the card has not enough free memory" else std.fmt.bufPrint(&x.why_room, "{s}", .{part.card.trouble()}) catch "the card failed";
        }
        errdefer if (x.on_card) x.there.close();
        const n = &x.net;
        const here = !x.on_card;
        const all = @max(x.batch, most_rows);
        const line = tapsLine(n);
        const some = @max(at_once, most_rows);
        const heads = n.heads * n.head;
        const groups = n.groups * n.head;
        const room = rows_of.Engine.roomFor(some, @max(line, @max(n.inner, heads)));
        const only: usize = @intFromBool(here);
        const list = .{
            .{ &x.away, x.batch * line },
            .{ &x.room, all * n.width },
            .{ &x.words, most_rows * n.width },
            .{ &x.codes, most_rows * codeLine(n) },
            .{ &x.normed, only * some * n.width },
            .{ &x.turned, only * n.block * n.width },
            .{ &x.fresh, only * some * n.width },
            .{ &x.change, only * n.block * n.changes() },
            .{ &x.q, only * n.block * heads },
            .{ &x.k, only * some * groups },
            .{ &x.v, only * some * groups },
            .{ &x.mixed, only * n.block * heads },
            .{ &x.gate, only * n.block * n.inner },
            .{ &x.up, only * n.block * n.inner },
            .{ &x.scores, only * n.block * x.m.vocabulary },
        };
        const kept = only * n.layers.len * x.slot_count * x.slotBytes() / 2;
        var bytes: usize = 4096 + room * @sizeOf(rows_of.Engine.Room) + 8 * all * n.head / 2 + 2 * kept;
        inline for (list) |one| bytes += 4 * one[1] + 64;
        x.body = page_region.reserve(bytes) catch return error.NotEnoughMemory;
        errdefer x.body.close();
        var space: exported.Storage = .init(x.body.bytes);
        x.engine = .{ .pool = pool, .room = space.take(rows_of.Engine.Room, room) catch return error.NotEnoughMemory, .exact = exact };
        x.turns = space.take([2]f32, all * n.head / 2) catch return error.NotEnoughMemory;
        x.memory = space.take(f16, kept) catch return error.NotEnoughMemory;
        inline for (list) |one| one[0].* = space.take(f32, one[1]) catch return error.NotEnoughMemory;
    }
    /// The weights go to the card, if that is where it is; `room`:
    /// `card.Part.staging` bytes.
    pub fn load(x: *Drafter, room: []u8) card.Error!void {
        if (x.on_card) try x.there.load(x, x.engine.pool, room);
    }
    /// The bytes of a matrix that is only read from the card from now on, one
    /// call after the other; null: that was all.
    pub fn gone(x: *const Drafter, i: usize) ?[]const u8 {
        if (!x.on_card) return null;
        if (i == 0) return x.net.join.bytes;
        const names = [_][]const u8{ "q", "k", "v", "o", "gate", "up", "down", "attention_change", "forward_change" };
        const layer = (i - 1) / names.len;
        if (layer >= x.net.layers.len) return null;
        inline for (names, 0..) |name, which| if ((i - 1) % names.len == which) return @field(x.net.layers[layer], name).bytes;
        unreachable;
    }
    /// Before the cards are closed. The file is the engine's to close.
    pub fn close(x: *Drafter) void {
        if (x.on_card) x.there.close();
        x.on_card = false;
        x.body.close();
    }
    pub fn title(x: *const Drafter) []const u8 {
        return x.file.name;
    }
    /// Bytes it has on its card.
    pub fn cardBytes(x: *const Drafter) u64 {
        return if (x.on_card) x.there.used else 0;
    }
    /// Answers that one pass can guess for.
    pub fn together(x: *const Drafter) usize {
        return @min(most_together, most_rows / x.net.block);
    }
    /// Tokens it can guess for one.
    pub fn longest(x: *const Drafter) usize {
        return x.net.block - 1;
    }
    fn tapsLine(n: *const Net) usize {
        return n.taps.len * n.width;
    }
    fn codeLine(n: *const Net) usize {
        return std.mem.alignForward(usize, n.rank, 64);
    }

    // ── What the model reads ────────────────────────────────────────────

    pub fn tapOf(x: *const Drafter, layer: usize) ?usize {
        return std.mem.indexOfScalar(usize, x.net.taps, layer);
    }
    pub fn isOn(x: *const Drafter, part: *const card.Part) bool {
        return x.on_card and x.there.part == part;
    }
    /// Rows that went into a tapped layer elsewhere: those of the pass from
    /// `first` on.
    pub fn take(x: *Drafter, tap: usize, first: usize, given: []const f32) void {
        const width = x.net.width;
        const line = tapsLine(&x.net);
        for (0..given.len / width) |i| @memcpy(x.away[(first + i) * line + tap * width ..][0..width], given[i * width ..][0..width]);
        x.brought[tap] = true;
    }
    /// The same on its own card.
    pub fn takeHere(x: *Drafter, tap: usize, from: u64, many: usize) card.Error!void {
        try x.there.takeHere(tap, from, many);
    }
    /// The last card is about to begin with these rows.
    pub fn begin(x: *Drafter, rows: []const Row) card.Error!void {
        if (!x.on_card) return;
        x.turnsOf(rows);
        try x.there.begin(x, rows);
    }
    /// The tapped layers are done with these rows.
    pub fn feed(x: *Drafter, rows: []const Row) card.Error!void {
        if (x.on_card) try x.there.feed(x, rows.len) else x.feedHere(rows);
        for (rows) |row| x.slots[row.slot].wrote(row.place, x.places);
    }
    fn turnsOf(x: *Drafter, rows: []const Row) void {
        const half = x.speeds.len;
        for (rows, 0..) |row, i| for (x.turns[i * half ..][0..half], x.speeds) |*to, speed| {
            const a = @as(f64, @floatFromInt(row.place)) * speed;
            to.* = .{ @floatCast(@cos(a)), @floatCast(@sin(a)) };
        };
    }
    /// The slot will read another conversation, which has only its first
    /// `common` places in common with this one.
    pub fn cut(x: *Drafter, slot: usize, common: usize) void {
        const s = &x.slots[slot];
        s.end = @min(s.end, common);
        s.first = @min(s.first, s.end);
    }
    /// The places up to `end` of one conversation become another's as well.
    pub fn copy(x: *Drafter, from: usize, to: usize, end: usize) card.Error!void {
        if (from == to) return x.cut(to, end);
        x.slots[to] = .{};
        if (x.on_card) try x.there.copy(x, from, to) else for (0..x.net.layers.len) |layer| {
            const size = x.slotBytes() / 2;
            const all = x.memory[layer * x.slot_count * size ..];
            @memcpy(all[to * size ..][0..size], all[from * size ..][0..size]);
        }
        x.slots[to] = x.slots[from];
        x.cut(to, end);
    }

    // ── Guesses ─────────────────────────────────────────────────────────

    /// Whether it has seen what comes before the last of these tokens. It may
    /// know only the end of it.
    pub fn knows(x: *const Drafter, slot: usize, tokens: usize) bool {
        const s = &x.slots[slot];
        return tokens > 1 and s.end >= tokens - 1 and s.first < tokens - 1;
    }
    /// Guesses for all of these answers, each of another conversation, in as
    /// few passes as they fit in (`together`). Between two passes of the model.
    pub fn guess(x: *Drafter, all: []Wanted) void {
        var some: [most_together]*Wanted = undefined;
        var count_now: usize = 0;
        for (all) |*one| {
            one.found = 0;
            if (x.broken or one.out.len == 0 or !x.knows(one.slot, one.tokens.len)) continue;
            const most = @min(one.out.len, x.longest());
            one.out = one.out[0..most];
            one.shares = one.shares[0..most];
            some[count_now] = one;
            count_now += 1;
            if (count_now == x.together()) {
                x.pass(some[0..count_now]);
                count_now = 0;
            }
        }
        if (count_now > 0) x.pass(some[0..count_now]);
    }
    fn pass(x: *Drafter, some: []const *Wanted) void {
        if (x.broken) return;
        const n = &x.net;
        const width = n.width;
        for (some, 0..) |one, i| {
            const known = one.tokens.len - 1;
            const s = &x.slots[one.slot];
            // The block will stand behind what is known, over the oldest.
            s.covered(known, n.block, x.places);
            x.firsts[i] = @intCast(s.first);
            for (0..n.block) |j| {
                x.rows[i * n.block + j] = .{ .slot = @intCast(one.slot), .place = @intCast(known + j) };
                // (the card has the words that are not known yet)
                if (x.on_card and j > 0) continue;
                const to = x.words[(i * n.block + j) * width ..][0..width];
                if (j > 1) @memcpy(to, x.words[(i * n.block + 1) * width ..][0..width]) else x.word(if (j == 0) one.tokens[known] else n.blank, to);
            }
        }
        x.turnsOf(x.rows[0 .. some.len * n.block]);
        @import("card_times.sig").all.lap("guesses: words");
        (if (x.on_card) x.there.think(x, some) else x.think(some)) catch |err| {
            x.broken = true;
            return std.log.warn("the model that guesses does so no more: {s}", .{@errorName(err)});
        };
        @import("card_times.sig").all.lap("guesses: the card");
        defer @import("card_times.sig").all.lap("guesses: walk");
        var at: usize = 0;
        for (some) |one| {
            one.found = x.walk(one.tokens[one.tokens.len - 1], at, one.out, one.shares);
            at += one.out.len;
        }
    }
    pub fn word(x: *const Drafter, token: u32, to: []f32) void {
        const m = x.m;
        // As the table has it: without the model's own factor and norm.
        exported.quantize.decodeRow(m.words.type, m.words.row(@min(token, m.vocabulary - 1)), to) catch unreachable;
        if (x.net.word_gain != 1) for (to) |*o| {
            o.* *= x.net.word_gain;
        };
    }
    /// Goes from token to token through the likeliest words of each place,
    /// whose first line is `at`.
    fn walk(x: *const Drafter, last: u32, at: usize, out: []u32, shares: []f32) usize {
        const n = &x.net;
        var token = last;
        for (out, shares, 0..) |*to, *share, i| {
            if (token >= x.m.vocabulary) return i;
            var pair: [most_rank]f32 = undefined;
            var next: [most_rank]f32 = undefined;
            exported.quantize.decodeRow(n.before.type, n.before.row(token), pair[0..n.rank]) catch unreachable;
            for (pair[0..n.rank], x.codes[(at + i) * codeLine(n) ..][0..n.rank]) |*a, b| a.* *= b;
            var scores: [tops_there]f32 = @splat(-std.math.inf(f32));
            const ids = x.ids[(at + i) * tops_there ..][0..n.tops];
            for (ids, x.values[(at + i) * tops_there ..][0..n.tops], scores[0..n.tops]) |id, value, *score| {
                if (id == no_word) continue;
                exported.quantize.decodeRow(n.after.type, n.after.row(id), next[0..n.rank]) catch unreachable;
                const more: f32 = @floatCast(matrix.sumProduct(pair[0..n.rank], next[0..n.rank]));
                score.* = if (n.cap_last) rows_of.capped(value * n.out_gain + more, n.out_cap) else rows_of.capped(value * n.out_gain, n.out_cap) + more;
            }
            var best: usize = 0;
            for (scores[0..n.tops], 0..) |score, j| if (score > scores[best]) {
                best = j;
            };
            if (!std.math.isFinite(scores[best])) return i;
            var sum: f32 = 0;
            for (scores[0..n.tops]) |score| sum += @exp(score - scores[best]);
            if (!std.math.isFinite(sum)) return i;
            token = ids[best];
            to.* = token;
            share.* = 1 / sum;
        }
        return out.len;
    }

    // ── On the processor ────────────────────────────────────────────────

    fn group(x: *const Drafter, layer: usize, slot: usize, which: usize) []f16 {
        const size = x.groupHalves();
        return x.memory[((layer * x.slot_count + slot) * 2 * x.net.groups + which) * size ..][0..size];
    }
    fn norms(from: []const f32, gain: []const f32, eps: f32, to: []f32) void {
        const width = gain.len;
        for (0..from.len / width) |i| matrix.norm(from[i * width ..][0..width], gain, eps, to[i * width ..][0..width]);
    }
    fn turn(x: *const Drafter, row: usize, one: []f32) void {
        const half = x.speeds.len;
        for (x.turns[row * half ..][0..half], one[0..half], one[half..][0..half]) |t, *a, *b| {
            const old = a.*;
            a.* = old * t[0] - b.* * t[1];
            b.* = old * t[1] + b.* * t[0];
        }
    }
    /// Keys and values in `k` and `v` go to where the rows' places are.
    fn keep(x: *Drafter, layer: usize, rows: []const Row) void {
        const n = &x.net;
        const h = n.head;
        norms(x.k[0 .. rows.len * n.groups * h], n.layers[layer].k_norm, n.eps, x.k);
        for (rows, 0..) |row, i| for (0..n.groups) |g| {
            const at = (i * n.groups + g) * h;
            x.turn(i, x.k[at..][0..h]);
            const spot = (row.place % x.places) * h;
            rows_of.toHalves(x.k[at..][0..h], x.group(layer, row.slot, g)[spot..].ptr);
            rows_of.toHalves(x.v[at..][0..h], x.group(layer, row.slot, n.groups + g)[spot..].ptr);
        };
    }
    fn feedHere(x: *Drafter, rows: []const Row) void {
        const n = &x.net;
        const line = tapsLine(n);
        var from: usize = 0;
        while (from < rows.len) : (from += at_once) {
            const some = rows[from..@min(rows.len, from + at_once)];
            const numbers = some.len * n.width;
            x.engine.product(&n.join, some.len, x.away[from * line ..][0 .. some.len * line], &.{}, x.fresh);
            norms(x.fresh[0..numbers], n.join_norm, n.eps, x.normed);
            x.turnsOf(some);
            for (n.layers, 0..) |*l, i| {
                x.engine.product(&l.k, some.len, x.normed[0..numbers], &.{}, x.k);
                x.engine.product(&l.v, some.len, x.normed[0..numbers], &.{}, x.v);
                x.keep(i, some);
            }
        }
    }
    /// As `Place.think`, one answer after the other.
    fn think(x: *Drafter, some: []const *Wanted) card.Error!void {
        const n = &x.net;
        const m = x.m;
        const width = n.width;
        const half = x.speeds.len;
        var at: usize = 0;
        for (some, 0..) |one, which| {
            const rows = x.rows[which * n.block ..][0..n.block];
            const now = x.words[which * n.block * width ..][0 .. n.block * width];
            // `turn` and `keep` count from the first row.
            if (which > 0) std.mem.copyForwards([2]f32, x.turns[0 .. n.block * half], x.turns[which * n.block * half ..][0 .. n.block * half]);
            for (n.layers, 0..) |*l, i| {
                norms(now, l.attention_norm, n.eps, x.normed);
                x.engine.product(&l.attention_change, n.block, x.normed, &.{}, x.change);
                x.convolve(l.attention_base, 0, x.normed, x.turned, false);
                x.engine.product(&l.q, n.block, x.turned, &.{}, x.q);
                x.engine.product(&l.k, n.block, x.turned, &.{}, x.k);
                x.engine.product(&l.v, n.block, x.turned, &.{}, x.v);
                norms(x.q[0 .. n.block * n.heads * n.head], l.q_norm, n.eps, x.q);
                for (0..n.block) |row| for (0..n.heads) |head| x.turn(row, x.q[(row * n.heads + head) * n.head ..][0..n.head]);
                x.keep(i, rows);
                const heed: Heed = .{ .x = x, .layer = i, .rows = rows, .first = x.firsts[which] };
                x.engine.pool.each(n.heads, &heed);
                x.engine.product(&l.o, n.block, x.mixed, &.{}, x.fresh);
                x.convolve(l.attention_base, 1, x.fresh, now, true);

                norms(now, l.forward_norm, n.eps, x.normed);
                x.engine.product(&l.forward_change, n.block, x.normed, &.{}, x.change);
                x.convolve(l.forward_base, 0, x.normed, x.turned, false);
                x.engine.product(&l.gate, n.block, x.turned, &.{}, x.gate);
                x.engine.product(&l.up, n.block, x.turned, &.{}, x.up);
                const inner = x.gate[0 .. n.block * n.inner];
                matrix.gate(inner, x.up[0..inner.len], inner);
                x.engine.product(&l.down, n.block, inner, &.{}, x.fresh);
                x.convolve(l.forward_base, 1, x.fresh, now, true);
            }
            const count_out = one.out.len;
            const ends = x.normed[0 .. count_out * width];
            norms(now[width..][0..ends.len], n.norm, n.eps, ends);
            x.engine.product(&n.hidden, count_out, ends, &.{}, x.fresh);
            const scores = x.scores[0 .. count_out * m.vocabulary];
            // As they come from the matrix, on whichever side that is.
            if (x.d.card.m != null) try x.d.card.wordsOf(count_out, ends, scores) else x.engine.product(&m.out, count_out, ends, &.{}, scores);
            for (0..count_out) |i| {
                @memcpy(x.codes[(at + i) * codeLine(n) ..][0..n.rank], x.fresh[i * n.rank ..][0..n.rank]);
                likeliest(scores[i * m.vocabulary ..][0..m.vocabulary], x.ids[(at + i) * tops_there ..][0..tops_there], x.values[(at + i) * tops_there ..][0..tops_there]);
            }
            at += count_out;
        }
    }
    fn convolve(x: *const Drafter, base: []const f32, side: usize, z: []const f32, to: []f32, add: bool) void {
        const n = &x.net;
        const width = n.width;
        const clusters = width / n.cluster;
        for (0..n.block) |row| {
            const out = to[row * width ..][0..width];
            if (!add) @memset(out, 0);
            for (0..@min(n.reach, row + 1)) |tap| {
                const from = z[(row - tap) * width ..][0..width];
                const its = base[(side * n.reach + tap) * width ..][0..width];
                const changes = x.change[row * n.changes() + (side * n.reach + tap) * clusters ..][0..clusters];
                for (changes, 0..) |more, g| for (out[g * n.cluster ..][0..n.cluster], from[g * n.cluster ..][0..n.cluster], its[g * n.cluster ..][0..n.cluster]) |*o, a, b| {
                    o.* += (b + more) * a;
                };
            }
        }
    }
    /// What one head reads for the tokens of a block.
    const Heed = struct {
        x: *Drafter,
        layer: usize,
        rows: []const Row,
        first: usize,

        pub fn run(s: *const Heed, head: usize) void {
            const x = s.x;
            const n = &x.net;
            const h = n.head;
            const g = head / (n.heads / n.groups);
            const slot = s.rows[0].slot;
            const keys = x.group(s.layer, slot, g);
            const values = x.group(s.layer, slot, n.groups + g);
            const end = s.rows[0].place + s.rows.len;
            var shares: [most_window + most_block]f32 = undefined;
            for (s.rows, 0..) |row, i| {
                const from = @max(s.first, (@as(usize, row.place) + 1) -| n.window);
                const q = x.q[(i * n.heads + head) * h ..][0..h];
                const its = shares[0 .. end - from];
                for (its, from..) |*to, place| to.* = rows_of.dotHalf(keys[(place % x.places) * h ..][0..h], q.ptr) * n.scale;
                _ = matrix.softmax(its);
                const out = x.mixed[(i * n.heads + head) * h ..][0..h];
                @memset(out, 0);
                for (its, from..) |share, place| rows_of.addHalf(out, values[(place % x.places) * h ..].ptr, share);
            }
        }
    };
};

/// The largest numbers and where they stand, the largest first and of equal
/// ones the first; `no_word` where there are no more.
fn likeliest(scores: []const f32, ids: []u32, values: []f32) void {
    @memset(ids, no_word);
    @memset(values, -std.math.inf(f32));
    const last = ids.len - 1;
    for (scores, 0..) |score, i| if (score > values[last]) {
        var to = last;
        while (to > 0 and score > values[to - 1]) : (to -= 1) {
            values[to] = values[to - 1];
            ids[to] = ids[to - 1];
        }
        values[to] = score;
        ids[to] = @intCast(i);
    };
}

test "the likeliest words of a row, and none where there are too few" {
    var ids: [4]u32 = undefined;
    var values: [4]f32 = undefined;
    likeliest(&.{ 1, 5, 3, 5, std.math.nan(f32), 2, 4 }, &ids, &values);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3, 6, 2 }, &ids);
    try std.testing.expectEqualSlices(f32, &.{ 5, 5, 4, 3 }, &values);
    likeliest(&.{ 1, 2 }, &ids, &values);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, no_word, no_word }, &ids);
}
test "a drafter knows which places it has kept" {
    const t = std.testing;
    var x: Drafter = .{ .places = 8, .slot_count = 2 };
    x.net.block = 4;
    const s = &x.slots[1];
    for (0..5) |i| s.wrote(i, 8);
    try t.expectEqual(Drafter.Slot{ .first = 0, .end = 5 }, s.*);
    try t.expect(x.knows(1, 6) and !x.knows(1, 7) and !x.knows(1, 1) and !x.knows(0, 6));
    // Guesses were wrong from the fourth place on.
    s.wrote(3, 8);
    try t.expect(s.first == 0 and s.end == 4);
    // A block covers what lies a round behind it.
    for (4..7) |i| s.wrote(i, 8);
    s.covered(6, 4, 8);
    try t.expectEqual(Drafter.Slot{ .first = 2, .end = 6 }, s.*);
    // The ring goes round.
    for (6..12) |i| s.wrote(i, 8);
    try t.expectEqual(Drafter.Slot{ .first = 4, .end = 12 }, s.*);
    // Another conversation with fewer places than are still there.
    x.cut(1, 3);
    try t.expect(!x.knows(1, 4));
    s.wrote(3, 8);
    s.wrote(4, 8);
    try t.expect(s.first == 3 and x.knows(1, 6));
    // Behind a gap it begins anew.
    s.wrote(20, 8);
    try t.expectEqual(Drafter.Slot{ .first = 20, .end = 21 }, s.*);
}
