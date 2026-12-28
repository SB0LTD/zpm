//! Dense and expert projections on the tensor cores. Activations are the
//! Q8 values the integer kernels use, times their scale, as f16; weights are
//! decoded to f16 as they are read. A warp keeps its f32 sums in registers
//! from the first block of a row to the last.
//!
//! The results differ from the integer kernels' in rounding only: those add
//! eight float lanes in GGML's order, these add in whatever order the tensor
//! cores use, on inputs rounded to f16.
//!
//! The order of the terms of a dot product is free. Sixteen of them make a
//! tile, of which a lane holds four, so the 32 weights of a sub-block are
//! two tiles: column c of the lanes holds weights 8c .. 8c + 7, the first
//! half in the first tile. These are one entry of an IQ codebook, or two
//! words of a Q4 or Q5 plane, and 16 contiguous bytes of activations.
const gpu = @import("gpu");
const common = @import("lfm3_kir");
const books = @import("quantized_linear").codebooks;
const kir = gpu.kir;
const Builder = common.Builder;
const V = kir.V;
const R = common.R;
const U = common.U;
const F = common.F;
const NO = common.NO;

/// Tokens in one fragment of activations.
pub const panel_tokens = 8;
/// Bytes of a block of 256 activations.
pub const packed_block = 512;

fn halves(b: *Builder, low: V, high: V) V {
    return b.bor(R(b.halfBits(low)), R(b.shl(R(b.halfBits(high)), 16)));
}

/// Bindings: Q8 bytes, scales, packed output. Parameters: blocks a token.
/// Grid: blocks, tokens.
pub fn packActivations(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var k = common.begin(storage, "qwen4_pack_activations", 32);
    var b = Builder.init(&k, caps);
    const AQ = k.binding();
    const AD = k.binding();
    const OUT = k.binding();
    k.param_words = 1;
    const block = b.add(R(b.mul(R(b.gid(1)), R(b.param(0)))), R(b.gid(0)));
    const scale = b.ld(AD, .f32, R(b.shl(R(block), 2)), 0, 5);
    const bytes = b.ldv(AQ, .u32, R(b.add(R(b.shl(R(block), 8)), R(b.shl(R(b.tid(0)), 3)))), 0, 2);
    var values: [8]V = undefined;
    for (&values, 0..) |*v, i| v.* = b.fmul(R(b.cvt(.i32, .f32, .rne, R(b.bfeS(R(b.as(.i32, common.at(bytes, i / 4))), U(@intCast((i % 4) * 8)), 8)))), R(scale));
    storeBlock(&b, OUT, block, values);
    try k.finish();
    return k;
}

fn storeBlock(b: *Builder, output: u8, block: V, values: [8]V) void {
    const out = b.k.vec(.u32, 4);
    for (0..4) |i| b.set(common.at(out, i), .mov, .u32, R(halves(b, values[i * 2], values[i * 2 + 1])), NO, NO);
    b.st(output, R(b.add(R(b.shl(R(block), 9)), R(b.shl(R(b.tid(0)), 4)))), 0, 7, out);
}

/// Rows of f32 rounded to the values Q8_K gives them, as packed activations:
/// `plain` + `packActivations` in one step, or, joined, silu(x) * y of a
/// row's first and second half. Bindings: input, output. Parameters: blocks
/// an output row, bytes from one input row to the next. Grid: blocks, rows.
pub fn roundActivations(storage: kir.Storage, caps: gpu.Caps, comptime joined: bool) !kir.Kernel {
    if (caps.subgroup != 32) return error.Unsupported;
    var k = common.begin(storage, if (joined) "qwen4_round_joined" else "qwen4_round_activations", 32);
    var b = Builder.init(&k, caps);
    const X = k.binding();
    const OUT = k.binding();
    k.param_words = 2;
    const t = b.tid(0);
    const source = b.add(R(b.mul(R(b.gid(1)), R(b.param(1)))), R(b.add(R(b.shl(R(b.gid(0)), 10)), R(b.shl(R(t), 5)))));
    var values: [8]V = undefined;
    for (0..2) |half| {
        const x = b.ldv(X, .f32, R(source), @intCast(half * 16), 4);
        for (0..4) |i| values[half * 4 + i] = common.at(x, i);
    }
    if (joined) {
        const other = b.add(R(source), R(b.shl(R(b.param(0)), 10)));
        for (0..2) |half| {
            const y = b.ldv(X, .f32, R(other), @intCast(half * 16), 4);
            for (0..4) |i| values[half * 4 + i] = b.fmul(R(b.silu(values[half * 4 + i])), R(common.at(y, i)));
        }
    }
    var largest = b.fabs(R(values[0]));
    for (values[1..]) |v| largest = b.fmax(R(largest), R(b.fabs(R(v))));
    largest = b.xorReduce(.fmax, .f32, largest, 32, t);
    const zero = b.fcmp(.eq, R(largest), F(0));
    const inverse = b.fdiv(F(127), R(b.sel(.f32, zero, F(1), R(largest))));
    const scale = b.fdiv(F(1), R(inverse));
    for (&values) |*v| v.* = b.fmul(R(b.frne(R(b.fmul(R(v.*), R(inverse))))), R(scale));
    storeBlock(&b, OUT, b.add(R(b.mul(R(b.gid(1)), R(b.param(0)))), R(b.gid(0))), values);
    try k.finish();
    return k;
}

/// `packActivations` for Q8_0 activations: a scale every 32 of them.
pub fn packActivationsQ8(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var k = common.begin(storage, "qwen4_pack_activations_q8", 32);
    var b = Builder.init(&k, caps);
    const AQ = k.binding();
    const AD = k.binding();
    const OUT = k.binding();
    k.param_words = 1;
    const t = b.tid(0);
    const block = b.add(R(b.mul(R(b.gid(1)), R(b.param(0)))), R(b.gid(0)));
    const scale = b.ld(AD, .f32, R(b.add(R(b.shl(R(block), 5)), R(b.shl(R(b.shr(R(t), 2)), 2)))), 0, 5);
    const bytes = b.ldv(AQ, .u32, R(b.add(R(b.shl(R(block), 8)), R(b.shl(R(t), 3)))), 0, 2);
    var values: [8]V = undefined;
    for (&values, 0..) |*v, i| v.* = b.fmul(R(b.cvt(.i32, .f32, .rne, R(b.bfeS(R(b.as(.i32, common.at(bytes, i / 4))), U(@intCast((i % 4) * 8)), 8)))), R(scale));
    storeBlock(&b, OUT, block, values);
    try k.finish();
    return k;
}

/// Q8_0 in its tiled layout: 1024 weights are 32 scales, then word i of each
/// of the 32 blocks. Bindings: weights, packed activations, output.
/// Parameters: 1024s a row, rows, floats from one token's results to the
/// next. Any number of rows. Grid: `q8Grid`.
pub fn denseQ8(storage: kir.Storage, caps: gpu.Caps, comptime panels: u32) !kir.Kernel {
    if (!caps.mma) return error.Unsupported;
    var k = common.begin(storage, "qwen4_dense_q8_tensor", 32);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const X = k.binding();
    const OUT = k.binding();
    k.param_words = 3;
    const tiles = b.param(0);
    const rows = b.param(1);
    const lane = b.tid(0);
    const column = b.band(R(lane), U(3));
    const row_in_tile = b.shr(R(lane), 2);
    const row = b.add(R(b.shl(R(b.gid(1)), 4)), R(row_in_tile));
    const first_token = b.mul(R(b.gid(0)), U(panels * panel_tokens));
    const sums = zeroSums(&b, 1, panels)[0];
    const fragments = weightFragments(&b, 1)[0];
    var bases: [2]V = undefined;
    for (&bases, 0..) |*base, half| {
        const own = b.umin(R(b.add(R(row), U(@intCast(half * 8)))), R(b.sub(R(rows), U(1))));
        base.* = b.mul(R(b.mul(R(own), R(tiles))), U(1088));
    }
    var inputs: [panels]V = undefined;
    const token_bytes = b.shl(R(tiles), 11);
    const input = b.add(R(b.mul(R(b.add(R(first_token), R(row_in_tile))), R(token_bytes))), R(b.shl(R(column), 4)));
    for (&inputs, 0..) |*address, i| address.* = if (i == 0) input else b.add(R(inputs[i - 1]), R(b.shl(R(token_bytes), 3)));
    const steps = b.shl(R(tiles), 2);
    const position = b.mov(.u32, U(0));
    const by_word = b.shl(R(column), 8);
    b.loop();
    const quarter = b.band(R(position), U(3));
    const chunk = b.mul(R(b.shr(R(position), 2)), U(1088));
    var scales: [2]V = undefined;
    var words: [2][2][2]V = undefined;
    for (bases, &scales, &words) |base, *scale, *own| {
        const at_chunk = b.add(R(base), R(chunk));
        scale.* = b.ldv(W, .u32, R(b.add(R(at_chunk), R(b.shl(R(quarter), 4)))), 0, 4);
        const at_words = b.add(R(b.add(R(at_chunk), R(b.shl(R(quarter), 5)))), R(by_word));
        for (own, 0..) |*word, p| for (word, 0..) |*four, i| {
            four.* = b.ldv(W, .u32, R(at_words), @intCast(64 + p * 128 + i * 16), 4);
        };
    }
    var ahead: [panels]V = undefined;
    loadPanels(&b, X, &inputs, 0, &ahead);
    for (0..8) |s| {
        const x = ahead;
        if (s + 1 < 8) loadPanels(&b, X, &inputs, s + 1, &ahead);
        for (scales, words, 0..) |scale_words, own, r| {
            const scale = b.half(common.at(scale_words, s / 2), s % 2 == 1);
            for (own, fragments) |word, a| {
                const bytes = b.as(.i32, common.at(word[s / 4], s % 4));
                var value: [4]V = undefined;
                for (&value, 0..) |*v, i| v.* = b.fmul(R(b.cvt(.i32, .f32, .rne, R(b.bfeS(R(bytes), U(@intCast(i * 8)), 8)))), R(scale));
                for (0..2) |p| b.set(common.at(a, p * 2 + r), .mov, .u32, R(halves(&b, value[p * 2], value[p * 2 + 1])), NO, NO);
            }
        }
        for (fragments, 0..) |fragment, p| for (0..panels) |i| b.mma(sums[i], fragment, common.at(x[i], p * 2));
    }
    for (inputs) |address| b.set(address, .iadd, .u32, R(address), U(packed_block), NO);
    b.set(position, .iadd, .u32, R(position), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(position), R(steps)));
    b.endloop();
    const stride = b.shl(R(b.param(2)), 2);
    const token = b.add(R(first_token), R(b.shl(R(column), 1)));
    for (0..2) |half| {
        const own = b.add(R(row), U(@intCast(half * 8)));
        b.if_(b.icmp(.u32, .lt, R(own), R(rows)));
        for (0..panels) |i| for (0..2) |odd| {
            const address = b.add(R(b.shl(R(own), 2)), R(b.mul(R(b.add(R(token), U(@intCast(i * 8 + odd)))), R(stride))));
            b.st(OUT, R(address), 0, 5, common.at(sums[i], half * 2 + odd));
        };
        b.endif();
    }
    try k.finish();
    return k;
}

pub fn q8Grid(rows: u32, tokens: u32, comptime panels: u32) ?[3]u32 {
    if (tokens % (panels * panel_tokens) != 0) return null;
    return .{ tokens / (panels * panel_tokens), (rows + 15) / 16, 1 };
}

pub const Format = enum { q4_striped, q5_k };

/// Rows and tokens of one warp, in fragments of sixteen and of eight.
pub const Shape = struct {
    row_tiles: u32 = 2,
    panels: u32 = 8,

    pub fn grid(self: Shape, rows: u32, tokens: u32) ?[3]u32 {
        const r = self.row_tiles * 16;
        const t = self.panels * panel_tokens;
        if (rows % r != 0 or tokens % t != 0) return null;
        return .{ tokens / t, rows / r, 1 };
    }
};

fn zeroSums(b: *Builder, comptime tiles: usize, comptime panels: usize) [tiles][panels]V {
    var sums: [tiles][panels]V = undefined;
    for (&sums) |*tile| for (tile) |*sum| {
        sum.* = b.k.vec(.f32, 4);
        for (0..4) |i| b.set(common.at(sum.*, i), .mov, .f32, F(0), NO, NO);
    };
    return sums;
}

/// Made once: a vector written an element at a time inside a loop is held
/// through all of it.
fn weightFragments(b: *Builder, comptime tiles: usize) [tiles][2]V {
    var fragments: [tiles][2]V = undefined;
    for (&fragments) |*tile| for (tile) |*fragment| {
        fragment.* = b.k.vec(.u32, 4);
    };
    return fragments;
}

fn loadPanels(b: *Builder, binding: u8, addresses: []const V, s: usize, out: []V) void {
    for (out, addresses) |*x, address| x.* = b.ldv(binding, .u32, R(address), @intCast(s * 64), 4);
}

/// Bindings: weights, packed activations, output. Parameters: blocks a row,
/// floats from one token's results to the next. Grid: `shape.grid`.
pub fn dense(storage: kir.Storage, caps: gpu.Caps, comptime format: Format, comptime shape: Shape) !kir.Kernel {
    if (!caps.mma) return error.Unsupported;
    const row_tiles = shape.row_tiles;
    const panels = shape.panels;
    var k = common.begin(storage, "qwen4_dense_tensor", 32);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const X = k.binding();
    const OUT = k.binding();
    k.param_words = 2;
    const blocks = b.param(0);
    const raw: u32 = switch (format) { .q4_striped => 144, .q5_k => 176 };
    const lane = b.tid(0);
    const column = b.band(R(lane), U(3));
    const row_in_tile = b.shr(R(lane), 2);
    const first_row = b.mul(R(b.gid(1)), U(row_tiles * 16));
    const first_token = b.mul(R(b.gid(0)), U(panels * panel_tokens));

    const sums = zeroSums(&b, row_tiles, panels);
    // Each thread reads rows r and r + 8 of its tiles.
    var weights: [row_tiles][2]V = undefined;
    const row_bytes = b.mul(R(blocks), U(raw));
    for (&weights, 0..) |*pair, tile| for (pair, 0..) |*address, half| {
        address.* = switch (format) {
            .q4_striped => b.add(R(b.mul(R(b.add(R(first_row), U(@intCast(tile * 16)))), R(row_bytes))), R(b.shl(R(b.add(R(row_in_tile), U(@intCast(half * 8)))), 4))),
            .q5_k => b.mul(R(b.add(R(b.add(R(first_row), R(row_in_tile))), U(@intCast(tile * 16 + half * 8)))), R(row_bytes)),
        };
    };
    var inputs: [panels]V = undefined;
    const token_bytes = b.shl(R(blocks), 9);
    const input = b.add(R(b.mul(R(b.add(R(first_token), R(row_in_tile))), R(token_bytes))), R(b.shl(R(column), 4)));
    const panel_bytes = b.shl(R(token_bytes), 3);
    for (&inputs, 0..) |*address, i| address.* = if (i == 0) input else b.add(R(inputs[i - 1]), R(panel_bytes));

    const Row = struct {
        d: V,
        dmin: V,
        scales: [2]V,
        minimums: [2]V,
        /// By word of the sub-block: four nibble words, and Q5's top bits.
        low: [2][4]V,
        high: [2]V,
    };
    var rows: [row_tiles][2]Row = undefined;
    const fragments = weightFragments(&b, row_tiles);
    const position = b.mov(.u32, U(0));
    b.loop();
    for (&rows, weights) |*pair, addresses| for (pair, addresses) |*row, address| {
        const h = b.ldv(W, .u32, R(address), 0, 4);
        switch (format) {
            .q4_striped => for (0..2) |word| {
                const words = b.ldv(W, .u32, R(b.add(R(address), R(b.shl(R(column), 9)))), @intCast(256 + word * 256), 4);
                for (&row.low[word], 0..) |*x, i| x.* = common.at(words, i);
            },
            .q5_k => {
                const at_word = b.add(R(address), R(b.shl(R(column), 3)));
                for (0..4) |i| {
                    const words = b.ldv(W, .u32, R(at_word), @intCast(48 + i * 32), 2);
                    for (0..2) |word| row.low[word][i] = common.at(words, word);
                }
                const words = b.ldv(W, .u32, R(at_word), 16, 2);
                for (0..2) |word| row.high[word] = common.at(words, word);
            },
        }
        const h1 = common.at(h, 1);
        const h2 = common.at(h, 2);
        const h3 = common.at(h, 3);
        row.d = b.half(common.at(h, 0), false);
        row.dmin = b.fneg(R(b.half(common.at(h, 0), true)));
        row.scales = .{ b.band(R(h1), U(0x3f3f3f3f)), b.bor(R(b.band(R(h3), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h1), 6)), U(0x03030303))), 4))) };
        row.minimums = .{ b.band(R(h2), U(0x3f3f3f3f)), b.bor(R(b.band(R(b.shr(R(h3), 4)), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h2), 6)), U(0x03030303))), 4))) };
    };
    var ahead: [panels]V = undefined;
    loadPanels(&b, X, &inputs, 0, &ahead);
    for (0..8) |s| {
        const x = ahead;
        if (s + 1 < 8) loadPanels(&b, X, &inputs, s + 1, &ahead);
        for (&rows, fragments, 0..) |*pair, a, tile| {
            for (pair, 0..) |*row, r| {
                const shift = U(@intCast(8 * (s % 4)));
                const scale = b.fmul(R(row.d), R(b.cvt(.u32, .f32, .rne, R(b.bfeU(R(row.scales[s / 4]), shift, 8)))));
                const minimum = b.fmul(R(row.dmin), R(b.cvt(.u32, .f32, .rne, R(b.bfeU(R(row.minimums[s / 4]), shift, 8)))));
                for (0..2) |word| {
                    var bytes = b.band(R(b.shr(R(row.low[word][s / 2]), @intCast(4 * (s % 2)))), U(0x0f0f0f0f));
                    if (format == .q5_k) bytes = b.bor(R(bytes), R(b.shl(R(b.band(R(b.shr(R(row.high[word]), @intCast(s))), U(0x01010101))), 4)));
                    var value: [4]V = undefined;
                    for (&value, 0..) |*v, i| v.* = b.op3(.ffma, .f32, R(b.cvt(.u32, .f32, .rne, R(b.bfeU(R(bytes), U(@intCast(i * 8)), 8)))), R(scale), R(minimum));
                    for (0..2) |p| b.set(common.at(a[word], p * 2 + r), .mov, .u32, R(halves(&b, value[p * 2], value[p * 2 + 1])), NO, NO);
                }
            }
            for (a, 0..) |fragment, p| for (0..panels) |i| b.mma(sums[tile][i], fragment, common.at(x[i], p * 2));
        }
    }
    const step: u32 = if (format == .q4_striped) raw * 16 else raw;
    for (weights) |pair| for (pair) |address| b.set(address, .iadd, .u32, R(address), U(step), NO);
    for (inputs) |address| b.set(address, .iadd, .u32, R(address), U(packed_block), NO);
    b.set(position, .iadd, .u32, R(position), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(position), R(blocks)));
    b.endloop();

    const stride = b.shl(R(b.param(1)), 2);
    const row4 = b.shl(R(b.add(R(first_row), R(row_in_tile))), 2);
    const token = b.add(R(first_token), R(b.shl(R(column), 1)));
    for (0..panels) |i| for (0..2) |odd| {
        const address = b.add(R(row4), R(b.mul(R(b.add(R(token), U(@intCast(i * 8 + odd)))), R(stride))));
        for (0..row_tiles) |tile| for (0..2) |half|
            b.st(OUT, R(address), @intCast((tile * 16 + half * 8) * 4), 5, common.at(sums[tile][i], half * 2 + odd));
    };
    try k.finish();
    return k;
}

// Experts. A plan groups a prompt chunk's routes by expert: `slots` lists the
// routes (row * active + rank) expert by expert, padded to whole panels, and
// `records` splits an expert's panels into the units one warp multiplies.

pub const experts = 256;
pub const active_experts = 8;
pub const expert_width = 512;
pub const hidden = 2048;
pub const record_panels = 4;
const absent = 0xffffffff;

/// Byte offsets inside the plan of a chunk of up to `rows` tokens.
pub const Plan = struct {
    rows: u32,

    pub const gate_grid = 0;
    pub const down_grid = 16;
    const counts = 64;
    const bases = counts + experts * 4;
    const records = bases + experts * 4;

    pub fn routes(self: Plan) u32 {
        return self.rows * active_experts;
    }
    pub fn slotCount(self: Plan) u32 {
        return self.routes() + experts * (panel_tokens - 1);
    }
    fn recordCount(self: Plan) u32 {
        return experts + self.routes() / (record_panels * panel_tokens);
    }
    fn slots(self: Plan) u32 {
        return records + self.recordCount() * 16;
    }
    fn ranks(self: Plan) u32 {
        return self.slots() + self.slotCount() * 4;
    }
    pub fn bytes(self: Plan) u32 {
        return self.ranks() + self.routes() * 4;
    }
};

pub const plan_threads = 256;

/// Bindings: plan. Grid: 1.
pub fn planClear(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var k = common.begin(storage, "qwen4_plan_clear", plan_threads);
    var b = Builder.init(&k, caps);
    const P = k.binding();
    b.st(P, R(b.shl(R(b.tid(0)), 2)), Plan.counts, 5, b.mov(.u32, U(0)));
    try k.finish();
    return k;
}

/// Bindings: routed experts, plan. Parameters: routes. Grid: routes / 256.
pub fn planCount(storage: kir.Storage, caps: gpu.Caps, comptime plan: Plan) !kir.Kernel {
    var k = common.begin(storage, "qwen4_plan_count", plan_threads);
    var b = Builder.init(&k, caps);
    const S = k.binding();
    const P = k.binding();
    k.param_words = 1;
    const route = b.add(R(b.mul(R(b.gid(0)), U(plan_threads))), R(b.tid(0)));
    b.if_(b.icmp(.u32, .lt, R(route), R(b.param(0))));
    const at_route = b.shl(R(route), 2);
    const expert = b.ld(S, .u32, R(at_route), 0, 5);
    const rank = k.atomic(.u32, .add, kir.global(P, 32), R(b.add(R(b.shl(R(expert), 2)), U(Plan.counts))), U(1));
    b.st(P, R(at_route), comptime plan.ranks(), 5, rank);
    b.endif();
    try k.finish();
    return k;
}

/// Bindings: plan. Grid: 1.
pub fn planLayout(storage: kir.Storage, caps: gpu.Caps, comptime plan: Plan) !kir.Kernel {
    var k = common.begin(storage, "qwen4_plan_layout", plan_threads);
    k.shared_bytes = experts * 4;
    var b = Builder.init(&k, caps);
    const P = k.binding();
    const expert = b.tid(0);
    const at_expert = b.shl(R(expert), 2);
    const count = b.ld(P, .u32, R(at_expert), Plan.counts, 5);
    const panels = b.shr(R(b.add(R(count), U(panel_tokens - 1))), 3);
    const records = b.shr(R(b.add(R(panels), U(record_panels - 1))), 2);
    const own = b.bor(R(panels), R(b.shl(R(records), 16)));
    const sum = b.mov(.u32, R(own));
    for (0..8) |bit| {
        const step: u32 = @as(u32, 1) << @intCast(bit);
        b.sts(R(at_expert), 0, sum, 1);
        b.barrier();
        b.if_(b.icmp(.u32, .ge, R(expert), U(step)));
        b.set(sum, .iadd, .u32, R(sum), R(b.lds(.u32, R(b.sub(R(at_expert), U(step * 4))), 0, 1)), NO);
        b.endif();
        b.barrier();
    }
    const before = b.sub(R(sum), R(own));
    const base = b.band(R(before), U(0xffff));
    b.st(P, R(at_expert), Plan.bases, 5, base);
    const record = b.shl(R(b.shr(R(before), 16)), 4);
    const done = b.mov(.u32, U(0));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(done), R(panels)));
    const entry = b.k.vec(.u32, 4);
    b.set(common.at(entry, 0), .mov, .u32, R(expert), NO, NO);
    b.set(common.at(entry, 1), .iadd, .u32, R(base), R(done), NO);
    b.set(common.at(entry, 2), .imin, .u32, R(b.sub(R(panels), R(done))), U(record_panels), NO);
    b.set(common.at(entry, 3), .mov, .u32, U(0), NO, NO);
    b.st(P, R(record), Plan.records, 7, entry);
    b.set(record, .iadd, .u32, R(record), U(16), NO);
    b.set(done, .iadd, .u32, R(done), U(record_panels), NO);
    b.endloop();
    const slot = b.shl(R(b.add(R(b.shl(R(base), 3)), R(count))), 2);
    const end = b.shl(R(b.add(R(base), R(panels))), 5);
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(slot), R(end)));
    b.st(P, R(slot), comptime plan.slots(), 5, b.mov(.u32, U(absent)));
    b.set(slot, .iadd, .u32, R(slot), U(4), NO);
    b.endloop();
    b.if_(b.icmp(.u32, .eq, R(expert), U(experts - 1)));
    const total = b.shr(R(sum), 16);
    for ([_]u32{ Plan.gate_grid, Plan.down_grid }, [_]u32{ expert_width / 16, hidden / 32 }) |grid, columns| {
        for ([_]V{ b.mov(.u32, U(columns)), total, b.mov(.u32, U(1)) }, 0..) |value, i| b.st(P, U(0), grid + @as(u32, @intCast(i * 4)), 5, value);
    }
    b.endif();
    try k.finish();
    return k;
}

/// Bindings: routed experts, plan. Parameters: routes. Grid: routes / 256.
pub fn planSlots(storage: kir.Storage, caps: gpu.Caps, comptime plan: Plan) !kir.Kernel {
    var k = common.begin(storage, "qwen4_plan_slots", plan_threads);
    var b = Builder.init(&k, caps);
    const S = k.binding();
    const P = k.binding();
    k.param_words = 1;
    const route = b.add(R(b.mul(R(b.gid(0)), U(plan_threads))), R(b.tid(0)));
    b.if_(b.icmp(.u32, .lt, R(route), R(b.param(0))));
    const at_route = b.shl(R(route), 2);
    const expert = b.ld(S, .u32, R(at_route), 0, 5);
    const base = b.ld(P, .u32, R(b.shl(R(expert), 2)), Plan.bases, 5);
    const slot = b.add(R(b.shl(R(base), 3)), R(b.ld(P, .u32, R(at_route), comptime plan.ranks(), 5)));
    b.st(P, R(b.shl(R(slot), 2)), comptime plan.slots(), 5, route);
    b.endif();
    try k.finish();
    return k;
}

pub const IqFormat = enum {
    iq1_s,
    iq1_m,
    iq2_xxs,
    iq2_xs,

    pub fn rawBytes(self: IqFormat) u32 {
        return switch (self) { .iq1_s => 50, .iq1_m => 56, .iq2_xxs => 66, .iq2_xs => 74 };
    }
    fn entries(self: IqFormat) u32 {
        return switch (self) { .iq1_s, .iq1_m => 2048, .iq2_xxs => 256, .iq2_xs => 512 };
    }
    /// Bytes of `table`: the entries, then the masks of 128 sign sets.
    pub fn tableBytes(self: IqFormat) u32 {
        return (self.entries() + 128) * 16;
    }
};

/// An IQ codebook as f16 (IQ2's magnitudes over 8), and the sign bits a
/// seven-bit sign set flips; the eighth sign is their parity.
pub fn table(format: IqFormat, output: []u16) void {
    const n = format.entries();
    for (0..n) |i| {
        const entry = switch (format) { .iq1_s, .iq1_m => books.iq1[i], .iq2_xxs => books.iq2_xxs[i], .iq2_xs => books.iq2_xs[i] };
        for (0..8) |j| {
            const byte: i8 = @bitCast(@as(u8, @truncate(entry >> @intCast(j * 8))));
            const value: f16 = switch (format) { .iq1_s, .iq1_m => @floatFromInt(byte), else => @as(f16, @floatFromInt(byte)) / 8 };
            output[i * 8 + j] = @bitCast(value);
        }
    }
    for (0..128) |i| for (0..8) |j| {
        output[(n + i) * 8 + j] = @as(u16, (books.iq2_signs[i] >> @intCast(j)) & 1) << 15;
    };
}

/// Weights are held 64 times as large, so that small ones stay normal f16.
const enlarge = 64;

fn half16(b: *Builder, binding: u8, base: V, offset: u32) V {
    return b.ld(binding, .u32, R(base), offset, 4);
}

fn blockScale(b: *Builder, W: u8, address: V, comptime format: IqFormat) V {
    const bits = switch (format) {
        .iq1_m => m: {
            const low = b.shr(R(half16(b, W, address, 48)), 12);
            const second = b.band(R(b.shr(R(half16(b, W, address, 50)), 8)), U(0xf0));
            const third = b.band(R(b.shr(R(half16(b, W, address, 52)), 4)), U(0xf00));
            const high = b.band(R(half16(b, W, address, 54)), U(0xf000));
            break :m b.bor(R(b.bor(R(low), R(second))), R(b.bor(R(third), R(high))));
        },
        else => half16(b, W, address, 0),
    };
    return b.fmul(R(b.half(bits, false)), F(enlarge));
}

/// The eight weights column c holds of sub-block s, two to a word.
fn entryWeights(b: *Builder, W: u8, T: u8, address: V, d: V, s: u32, column: V, comptime format: IqFormat) [4]V {
    const by_column = b.add(R(address), R(column));
    var index: V = undefined;
    var signs: V = .none;
    var factor: V = undefined;
    var delta: V = .none;
    switch (format) {
        .iq1_s, .iq1_m => {
            const mixed = format == .iq1_m;
            const low = b.ld(W, .u32, R(by_column), (if (mixed) @as(u32, 0) else 2) + s * 4, 3);
            const word = half16(b, W, address, (if (mixed) @as(u32, 32) else 34) + s * 2);
            const own = b.op2(.shr, .u32, R(word), R(b.mul(R(column), U(if (mixed) 4 else 3))));
            index = b.bor(R(low), R(b.shl(R(b.band(R(own), U(7))), 8)));
            // (its place in the sign bit of 1/8)
            delta = b.band(R(b.shl(R(if (mixed) own else word), if (mixed) 28 else 16)), U(0x80000000));
            const bits = if (mixed) m: {
                const scales = half16(b, W, address, 48 + s / 2 * 2);
                break :m b.op2(.shr, .u32, R(scales), R(b.add(R(b.mul(R(b.shr(R(column), 1)), U(3))), U((s % 2) * 6))));
            } else b.shr(R(word), 12);
            factor = b.band(R(bits), U(7));
        },
        .iq2_xxs => {
            index = b.ld(W, .u32, R(by_column), 2 + s * 8, 3);
            const aux = b.bor(R(half16(b, W, address, 6 + s * 8)), R(b.shl(R(half16(b, W, address, 8 + s * 8)), 16)));
            signs = b.band(R(b.op2(.shr, .u32, R(aux), R(b.mul(R(column), U(7))))), U(127));
            factor = b.shr(R(aux), 28);
        },
        .iq2_xs => {
            const entry = half16(b, W, b.add(R(by_column), R(column)), 2 + s * 8);
            index = b.band(R(entry), U(511));
            signs = b.shr(R(entry), 9);
            const pair = b.ld(W, .u32, R(address), 66 + s, 3);
            factor = b.band(R(b.op2(.shr, .u32, R(pair), R(b.shl(R(b.shr(R(column), 1)), 2)))), U(15));
        },
    }
    const single = b.fmul(R(d), R(b.cvt(.u32, .f32, .rne, R(b.add(R(b.shl(R(factor), 1)), U(1))))));
    const scale = twice(b, b.halfBits(single));
    const entry = b.ldv(T, .u32, R(b.shl(R(index), 4)), 0, 4);
    var out: [4]V = undefined;
    if (delta != .none) {
        const offset = twice(b, b.halfBits(b.fmul(R(single), R(b.as(.f32, b.bor(R(delta), U(@bitCast(@as(f32, 0.125)))))))));
        for (&out, 0..) |*w, i| w.* = b.op3(.hmad, .u32, R(common.at(entry, i)), R(scale), R(offset));
    } else {
        const flips = b.ldv(T, .u32, R(b.shl(R(signs), 4)), format.entries() * 16, 4);
        const zero = b.mov(.u32, U(0));
        for (&out, 0..) |*w, i| w.* = b.op3(.hmad, .u32, R(b.op2(.xor, .u32, R(common.at(entry, i)), R(common.at(flips, i)))), R(scale), R(zero));
    }
    return out;
}

fn twice(b: *Builder, bits: V) V {
    return b.bor(R(bits), R(b.shl(R(bits), 16)));
}

/// One record's product for `tiles` row tiles; the sums are `enlarge` times
/// the result.
fn expertProduct(b: *Builder, W: u8, X: u8, T: u8, bases: [2]V, row_bytes: u32, inputs: []const V, comptime format: IqFormat, comptime width: u32, comptime panels: usize) [2][panels]V {
    const raw = comptime format.rawBytes();
    const lane = b.tid(0);
    const column = b.band(R(lane), U(3));
    const sums = zeroSums(b, 2, panels);
    const fragments = weightFragments(b, 2);
    var addresses: [panels]V = undefined;
    for (&addresses, inputs[0..panels]) |*to, from| to.* = b.mov(.u32, R(from));
    var weights: [2][2]V = undefined;
    for (&weights, bases) |*pair, base| for (pair, 0..) |*address, half| {
        address.* = b.add(R(base), U(@as(u32, @intCast(half)) * 8 * row_bytes));
    };
    const left = b.mov(.u32, U(width / 256));
    b.loop();
    var d: [2][2]V = undefined;
    for (&d, weights) |*pair, at_row| for (pair, at_row) |*x, address| {
        x.* = blockScale(b, W, address, format);
    };
    var ahead: [panels]V = undefined;
    loadPanels(b, X, &addresses, 0, &ahead);
    for (0..8) |s| {
        const x = ahead;
        if (s + 1 < 8) loadPanels(b, X, &addresses, s + 1, &ahead);
        for (weights, d, fragments, 0..) |at_row, scales, a, tile| {
            for (at_row, scales, 0..) |address, scale, r| {
                const words = entryWeights(b, W, T, address, scale, @intCast(s), column, format);
                for (words, 0..) |word, i| b.set(common.at(a[i / 2], (i % 2) * 2 + r), .mov, .u32, R(word), NO, NO);
            }
            for (a, 0..) |fragment, p| for (0..panels) |i| b.mma(sums[tile][i], fragment, common.at(x[i], p * 2));
        }
    }
    for (weights) |pair| for (pair) |address| b.set(address, .iadd, .u32, R(address), U(raw), NO);
    for (addresses) |address| b.set(address, .iadd, .u32, R(address), U(packed_block), NO);
    b.set(left, .iadd, .u32, R(left), U(0xffffffff), NO);
    b.brk(b.icmp(.u32, .eq, R(left), U(0)));
    b.endloop();
    return sums;
}

/// silu(gate) * up of every slot's token. Bindings: experts, packed
/// activations by token, table, plan, output (512 f32 a slot). Parameters:
/// an expert's bytes, the last token. Grid: the plan's `gate_grid`.
pub fn expertGate(storage: kir.Storage, caps: gpu.Caps, comptime format: IqFormat, comptime plan: Plan) !kir.Kernel {
    return expertKernel(storage, caps, format, plan, false);
}

/// Bindings: experts, packed activations by slot, table, plan, output (2048
/// f32 a route). Parameters: an expert's bytes, where its down projection
/// starts. Grid: the plan's `down_grid`.
pub fn expertDown(storage: kir.Storage, caps: gpu.Caps, comptime format: IqFormat, comptime plan: Plan) !kir.Kernel {
    return expertKernel(storage, caps, format, plan, true);
}

fn expertKernel(storage: kir.Storage, caps: gpu.Caps, comptime format: IqFormat, comptime plan: Plan, comptime down: bool) !kir.Kernel {
    if (!caps.mma) return error.Unsupported;
    var k = common.begin(storage, if (down) "qwen4_expert_down_tensor" else "qwen4_expert_gate_tensor", 32);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const X = k.binding();
    const T = k.binding();
    const P = k.binding();
    const OUT = k.binding();
    k.param_words = 2;
    const width: u32 = if (down) expert_width else hidden;
    const row_bytes = width / 256 * format.rawBytes();
    const lane = b.tid(0);
    const column = b.band(R(lane), U(3));
    const row_in_tile = b.shr(R(lane), 2);
    const record = b.ldv(P, .u32, R(b.shl(R(b.gid(1)), 4)), Plan.records, 4);
    const first_slot = b.shl(R(common.at(record, 1)), 3);
    const count = common.at(record, 2);
    const row = b.add(R(b.mul(R(b.gid(0)), U(if (down) 32 else 16))), R(row_in_tile));
    var base = b.add(R(b.mul(R(common.at(record, 0)), R(b.param(0)))), R(b.mul(R(row), U(row_bytes))));
    if (down) base = b.add(R(base), R(b.param(1)));
    // The second tile: the next sixteen rows, or the same rows of `up`.
    const bases = [2]V{ base, b.add(R(base), U((if (down) @as(u32, 16) else expert_width) * row_bytes)) };

    inline for (.{ 1, 2, record_panels }) |panels| {
        const last = panels == record_panels;
        if (!last) b.if_(b.icmp(.u32, .le, R(count), U(panels)));
        var inputs: [panels]V = undefined;
        for (&inputs, 0..) |*input, i| {
            const slot = b.add(R(b.add(R(first_slot), R(row_in_tile))), U(@intCast(i * panel_tokens)));
            const source = if (down) slot else b.umin(R(b.shr(R(b.ld(P, .u32, R(b.shl(R(slot), 2)), comptime plan.slots(), 5)), 3)), R(b.param(1)));
            input.* = b.add(R(b.mul(R(source), U(width * 2))), R(b.shl(R(column), 4)));
        }
        const sums = expertProduct(&b, W, X, T, bases, row_bytes, &inputs, format, width, panels);
        const shrink = F(1.0 / @as(f32, enlarge));
        for (0..panels) |i| {
            // The fourth panel after a record of three is the next expert's.
            const guarded = last and i == record_panels - 1;
            if (guarded) b.if_(b.icmp(.u32, .eq, R(count), U(record_panels)));
            for (0..2) |odd| {
                const slot = b.add(R(b.add(R(first_slot), R(b.shl(R(column), 1)))), U(@intCast(i * panel_tokens + odd)));
                if (down) {
                    const route = b.ld(P, .u32, R(b.shl(R(slot), 2)), comptime plan.slots(), 5);
                    const address = b.add(R(b.mul(R(route), U(hidden * 4))), R(b.shl(R(row), 2)));
                    b.if_(b.icmp(.u32, .ne, R(route), U(absent)));
                    for (0..2) |tile| for (0..2) |half|
                        b.st(OUT, R(address), @intCast((tile * 16 + half * 8) * 4), 5, b.fmul(R(common.at(sums[tile][i], half * 2 + odd)), shrink));
                    b.endif();
                } else {
                    const address = b.add(R(b.mul(R(slot), U(expert_width * 4))), R(b.shl(R(row), 2)));
                    for (0..2) |half| {
                        const gate = b.fmul(R(common.at(sums[0][i], half * 2 + odd)), shrink);
                        const up = b.fmul(R(common.at(sums[1][i], half * 2 + odd)), shrink);
                        b.st(OUT, R(address), @intCast(half * 32), 5, b.fmul(R(b.silu(gate)), R(up)));
                    }
                }
            }
            if (guarded) b.endif();
        }
        if (!last) b.else_();
    }
    b.endif();
    b.endif();
    try k.finish();
    return k;
}
