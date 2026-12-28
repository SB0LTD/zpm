//! Low-bit expert and Q5_K linear kernels. Each aligned eight-thread team
//! consumes one matrix row, one 32-element group per lane. The codebook is
//! uploaded once in signed-byte form, so an IQ grid costs two integer dots.
//! IQ2 kernels read only the table's unsigned prefix (2 or 4 KiB, so it
//! stays in L1) and apply the block's sign bits to the loaded bytes.
const gpu = @import("gpu");
const common = @import("lfm3_kir");
const kir = gpu.kir;
const Builder = common.Builder;
const V = kir.V;
const R = common.R;
const U = common.U;
const I = common.I;
const F = common.F;
const NO = common.NO;

pub const tensor = @import("qwen4_tensor_kir.sig");

pub const Format = enum {
    q4_k, q5_k, iq1_s, iq1_m, iq2_xxs, iq2_xs,

    pub fn rawBytes(self: Format) u32 {
        return switch (self) { .q4_k => 144, .q5_k => 176, .iq1_s => 50, .iq1_m => 56, .iq2_xxs => 66, .iq2_xs => 74 };
    }
};

pub const threads = 128;
pub const lanes = 8;
pub const rows_per_group = threads / lanes;
pub const union_targets = 4;
pub const union_record_bytes = (2 + union_targets) * 4;
pub const persistent_union_groups = 16;
pub const compact_union_groups = 64;

pub fn groups(rows: u32) [3]u32 { return .{ (rows + rows_per_group - 1) / rows_per_group, 1, 1 }; }

const Bindings = struct { weights: u8, activation: u8, scales: u8, sums: u8, table: u8 };

fn u8At(b: *Builder, binding: u8, base: V, offset: u32) V {
    return b.ld(binding, .u32, R(base), offset, 3);
}

fn u16At(b: *Builder, binding: u8, base: V, offset: u32) V {
    return b.ld(binding, .u32, R(base), offset, 4);
}

fn shifted(b: *Builder, value: V, shift: V) V {
    return b.op2(.shr, .u32, R(value), R(shift));
}

fn floatInt(b: *Builder, value: V) V { return b.i2f(b.as(.i32, value)); }

/// Spread four sign bits to the low bit of each byte of a word.
fn signBytes(b: *Builder, bits: V) V {
    return b.band(R(b.mul(R(bits), U(0x00204081))), U(0x01010101));
}

/// Negate the selected bytes of a packed word. IQ2 magnitudes are never
/// zero, so the +1 of each two's complement byte stays inside its byte.
fn negateBytes(b: *Builder, word: V, ones: V) V {
    const flipped = b.op2(.xor, .u32, R(word), R(b.mul(R(ones), U(255))));
    return b.add(R(flipped), R(ones));
}

/// An IQ2 group stores seven signs. The eighth makes the count even.
fn applySigns(b: *Builder, words: [2]V, sign: V) [2]V {
    const folded = b.band(R(b.op2(.xor, .u32, R(sign), R(b.shr(R(sign), 4)))), U(15));
    const parity = b.band(R(shifted(b, b.mov(.u32, U(0x6996)), folded)), U(1));
    const upper = b.bor(R(b.shr(R(sign), 4)), R(b.shl(R(parity), 3)));
    return .{
        negateBytes(b, words[0], signBytes(b, b.band(R(sign), U(15)))),
        negateBytes(b, words[1], signBytes(b, upper)),
    };
}

/// Each lane owns 32 contiguous activation bytes. Load them in two
/// aligned vectors, and expose independent codebook loads to the scheduler
/// before issuing the ordered integer dots.
fn gridDotsTile(b: *Builder, bind: Bindings, codes: [4]V, signs: ?[4]V, comptime tokens: usize, inputs: [tokens]V, comptime split: bool) [2][tokens]V {
    var weights: [4][2]V = undefined;
    for (codes, &weights) |code, *weight| {
        const pair = b.ldv(bind.table, .u32, R(b.shl(R(code), 3)), 0, 2);
        weight.* = .{ common.at(pair, 0), common.at(pair, 1) };
    }
    if (signs) |values| for (values, &weights) |sign, *weight| {
        weight.* = applySigns(b, weight.*, sign);
    };
    var activation_lo: [tokens]V = undefined;
    var activation_hi: [tokens]V = undefined;
    for (inputs, &activation_lo, &activation_hi) |input, *lo, *hi| {
        lo.* = b.ldv(bind.activation, .u32, R(input), 0, 4);
        hi.* = b.ldv(bind.activation, .u32, R(input), 16, 4);
    }
    var accumulators: [tokens]V = undefined;
    var first_halves: [tokens]V = undefined;
    for (&accumulators) |*acc| acc.* = b.mov(.i32, I(0));
    for (weights, 0..) |weight, chunk| {
        for (activation_lo, activation_hi, &accumulators) |lo, hi, *acc| {
            const input = if (chunk < 2) lo else hi;
            const word = (chunk % 2) * 2;
            const initial = b.dot4(.s8s8, R(weight[0]), R(common.at(input, word)), R(acc.*));
            acc.* = b.dot4(.s8s8, R(weight[1]), R(common.at(input, word + 1)), R(initial));
        }
        if (split and chunk == 1) {
            first_halves = accumulators;
            for (&accumulators) |*acc| acc.* = b.mov(.i32, I(0));
        }
    }
    return .{if (split) first_halves else accumulators, accumulators};
}

fn iq1Group(b: *Builder, bind: Bindings, weights: V, input: V, lane: V, comptime mixed: bool) V {
    return iq1GroupTile(b, bind, weights, 1, .{input}, lane, mixed)[0];
}

fn iq1GroupTile(b: *Builder, bind: Bindings, weights: V, comptime tokens: usize, inputs: [tokens]V, lane: V, comptime mixed: bool) [tokens]V {
    const lane4 = b.shl(R(lane), 2);
    const lane2 = b.shl(R(lane), 1);
    const low = b.add(R(weights), R(lane4));
    const high_addr = b.add(R(weights), R(lane2));
    const high = u16At(b, bind.weights, high_addr, if (mixed) 32 else 34);
    var d: V = undefined;
    var scale_word: V = undefined;
    if (mixed) {
        const s0 = u16At(b, bind.weights, weights, 48);
        const s1 = u16At(b, bind.weights, weights, 50);
        const s2 = u16At(b, bind.weights, weights, 52);
        const s3 = u16At(b, bind.weights, weights, 54);
        const low_d = b.shr(R(s0), 12);
        const mid_d = b.band(R(b.shr(R(s1), 8)), U(0xf0));
        const upper_d = b.band(R(b.shr(R(s2), 4)), U(0xf00));
        const high_d = b.band(R(s3), U(0xf000));
        d = b.half(b.bor(R(b.bor(R(low_d), R(mid_d))), R(b.bor(R(upper_d), R(high_d)))), false);
        const scale_addr = b.add(R(weights), R(b.band(R(lane), U(6))));
        scale_word = u16At(b, bind.weights, scale_addr, 48);
    } else {
        d = b.half(u16At(b, bind.weights, weights, 0), false);
        scale_word = high;
    }
    const low_words = [_]V{u16At(b, bind.weights, low, if (mixed) 0 else 2), u16At(b, bind.weights, low, if (mixed) 2 else 4)};
    var codes: [4]V = undefined;
    for (&codes, 0..) |*code, i| {
        const chunk: u32 = @intCast(i);
        const shift = chunk * @as(u32, if (mixed) 4 else 3);
        const upper = b.shl(R(b.band(R(b.shr(R(high), shift)), U(7))), 8);
        const negative = b.shl(R(b.band(R(b.shr(R(high), if (mixed) shift + 3 else 15)), U(1))), 11);
        const lower = b.band(R(b.shr(R(low_words[i/2]), @intCast((i % 2)*8))), U(255));
        code.* = b.bor(R(b.bor(R(upper), R(lower))), R(negative));
    }
    const halves = gridDotsTile(b, bind, codes, null, tokens, inputs, mixed);
    const first_halves = halves[0];
    const accumulators = halves[1];
    const scale = b.fmul(R(d), F(0.125));
    var contributions: [tokens]V = undefined;
    if (!mixed) {
        const bits = b.band(R(b.shr(R(scale_word), 12)), U(7));
        const factor = b.add(R(b.shl(R(bits), 1)), U(1));
        for (&contributions, accumulators) |*result, value| {
            result.* = b.fmul(R(scale), R(b.fmul(R(floatInt(b, factor)), R(floatInt(b, value)))));
        }
        return contributions;
    }
    const shift = b.mul(R(b.band(R(lane), U(1))), U(6));
    const lower = b.band(R(shifted(b, scale_word, shift)), U(7));
    const upper = b.band(R(shifted(b, scale_word, b.add(R(shift), U(3)))), U(7));
    const factor0 = b.add(R(b.shl(R(lower), 1)), U(1));
    const factor1 = b.add(R(b.shl(R(upper), 1)), U(1));
    for (&contributions, first_halves, accumulators) |*result, first, second| {
        const sum = b.imadS(R(first), R(factor0), R(b.imulS(R(second), R(factor1))));
        result.* = b.fmul(R(scale), R(floatInt(b, sum)));
    }
    return contributions;
}

/// Share the IQ2_XS codebook reads while retaining the two independent
/// 16-element integer sums and their original scale factors.
fn iq2XsGroupTile(b: *Builder, bind: Bindings, weights: V, comptime tokens: usize, inputs: [tokens]V, lane: V) [tokens]V {
    const group = b.add(R(weights), R(b.shl(R(lane), 3)));
    const d = b.half(u16At(b, bind.weights, weights, 0), false);
    const scale_byte = u8At(b, bind.weights, b.add(R(weights), R(lane)), 66);
    var codes: [4]V = undefined;
    var signs: [4]V = undefined;
    for (&codes, &signs, 0..) |*code, *sign, i| {
        const entry = u16At(b, bind.weights, group, @intCast(2 + i * 2));
        code.* = b.band(R(entry), U(511));
        sign.* = b.shr(R(entry), 9);
    }
    const halves = gridDotsTile(b, bind, codes, signs, tokens, inputs, true);
    const scale = b.fmul(R(d), F(0.125));
    const factor0 = b.add(R(b.shl(R(b.band(R(scale_byte), U(15))), 1)), U(1));
    const factor1 = b.add(R(b.shl(R(b.shr(R(scale_byte), 4)), 1)), U(1));
    var contributions: [tokens]V = undefined;
    for (&contributions, halves[0], halves[1]) |*result, first, second| {
        const sum = b.imadS(R(first), R(factor0), R(b.imulS(R(second), R(factor1))));
        result.* = b.fmul(R(scale), R(floatInt(b, sum)));
    }
    return contributions;
}

/// The IQ2_XXS codebook words and scale belong to the weight group, so
/// a shared expert can use the same decode for all of its token rows.
fn iq2XxsGroupTile(b: *Builder, bind: Bindings, weights: V, comptime tokens: usize, inputs: [tokens]V, lane: V) [tokens]V {
    const group = b.add(R(weights), R(b.shl(R(lane), 3)));
    const d = b.half(u16At(b, bind.weights, weights, 0), false);
    const aux = b.bor(R(u16At(b, bind.weights, group, 6)), R(b.shl(R(u16At(b, bind.weights, group, 8)), 16)));
    const low_words = [_]V{u16At(b, bind.weights, group, 2), u16At(b, bind.weights, group, 4)};
    var codes: [4]V = undefined;
    var signs: [4]V = undefined;
    for (&codes, &signs, 0..) |*code, *sign, i| {
        code.* = b.band(R(b.shr(R(low_words[i/2]), @intCast((i % 2)*8))), U(255));
        sign.* = b.band(R(b.shr(R(aux), @as(u32, @intCast(i * 7)))), U(127));
    }
    const integers = gridDotsTile(b, bind, codes, signs, tokens, inputs, false)[1];
    const base_scale = b.fmul(R(d), F(0.125));
    const factor = b.add(R(b.shl(R(b.shr(R(aux), 28)), 1)), U(1));
    var contributions: [tokens]V = undefined;
    for (integers, &contributions) |integer, *contribution| contribution.* = b.fmul(R(base_scale), R(floatInt(b, b.imulS(R(integer), R(factor)))));
    return contributions;
}

fn qkGroup(b: *Builder, bind: Bindings, weights: V, activation: V, sums: V, lane: V, comptime q5: bool) V {
    return qkGroupTile(b, bind, weights, 1, .{activation}, .{sums}, lane, q5)[0];
}

/// The Q4 expert planes have 16-byte-aligned rows and block strides.
/// Load each lane's entire nibble group and signed input in two vectors.
fn q4GroupVector(b: *Builder, bind: Bindings, weights: V, activation: V, sums: V, lane: V) V {
    const header = b.ldv(bind.weights, .u32, R(weights), 0, 4);
    const d = b.half(header, false);
    const dmin = b.half(header, true);
    const byte = b.shl(R(b.band(R(lane), U(3))), 3);
    const slo = b.bfeU(R(common.at(header, 1)), R(byte), 8);
    const mlo = b.bfeU(R(common.at(header, 2)), R(byte), 8);
    const hi = b.bfeU(R(common.at(header, 3)), R(byte), 8);
    const low_group = b.icmp(.u32, .lt, R(lane), U(4));
    const sc = b.sel(.u32, low_group, R(b.band(R(slo), U(63))), R(b.bor(R(b.band(R(hi), U(15))), R(b.shl(R(b.shr(R(slo), 6)), 4)))));
    const mn = b.sel(.u32, low_group, R(b.band(R(mlo), U(63))), R(b.bor(R(b.shr(R(hi), 4)), R(b.shl(R(b.shr(R(mlo), 6)), 4)))));
    const base = b.add(R(weights), R(b.shl(R(b.shr(R(lane), 1)), 5)));
    const shift = b.shl(R(b.band(R(lane), U(1))), 2);
    const w0 = b.ldv(bind.weights, .u32, R(base), 16, 4);
    const w1 = b.ldv(bind.weights, .u32, R(base), 32, 4);
    const a0 = b.ldv(bind.activation, .u32, R(activation), 0, 4);
    const a1 = b.ldv(bind.activation, .u32, R(activation), 16, 4);
    var dot = b.mov(.i32, I(0));
    for (0..8) |i| {
        const word = common.at(if (i < 4) w0 else w1, i % 4);
        const aq = common.at(if (i < 4) a0 else a1, i % 4);
        const lo = b.band(R(shifted(b, word, shift)), U(0x0f0f0f0f));
        dot = b.dot4(.s8u8, R(aq), R(lo), R(dot));
    }
    return qkAffine(b, bind, sums, dot, d, dmin, sc, mn);
}

fn qkAffine(b: *Builder, bind: Bindings, sums: V, dot: V, d: V, dmin: V, sc: V, mn: V) V {
    const packed_sums = b.ld(bind.sums, .u32, R(sums), 0, 5);
    const joined = b.op3(.imad, .u32, R(packed_sums), U(65536), R(packed_sums));
    const sum = b.op2(.shr, .i32, R(b.as(.i32, joined)), U(16));
    const primary = b.fmul(R(d), R(floatInt(b, b.imulS(R(dot), R(sc)))));
    const affine = b.fmul(R(dmin), R(floatInt(b, b.imulS(R(sum), R(mn)))));
    return b.fsub(R(primary), R(affine));
}

/// Decode each weight word once and issue an integer dot for every input row.
fn qkGroupTile(b: *Builder, bind: Bindings, weights: V, comptime tokens: usize, activations: [tokens]V, sums: [tokens]V, lane: V, comptime q5: bool) [tokens]V {
    const d = b.half(u16At(b, bind.weights, weights, 0), false);
    const dmin = b.half(u16At(b, bind.weights, weights, 2), false);
    const header = b.add(R(weights), R(b.band(R(lane), U(3))));
    const slo = u8At(b, bind.weights, header, 4);
    const mlo = u8At(b, bind.weights, header, 8);
    const hi = u8At(b, bind.weights, header, 12);
    const low_group = b.icmp(.u32, .lt, R(lane), U(4));
    const sc = b.sel(.u32, low_group, R(b.band(R(slo), U(63))), R(b.bor(R(b.band(R(hi), U(15))), R(b.shl(R(b.shr(R(slo), 6)), 4)))));
    const mn = b.sel(.u32, low_group, R(b.band(R(mlo), U(63))), R(b.bor(R(b.shr(R(hi), 4)), R(b.shl(R(b.shr(R(mlo), 6)), 4)))));
    const qbase = b.add(R(weights), R(b.shl(R(b.shr(R(lane), 1)), 5)));
    const shift = b.shl(R(b.band(R(lane), U(1))), 2);
    var dots: [tokens]V = undefined;
    for (&dots) |*dot| dot.* = b.mov(.i32, I(0));
    for (0..8) |i| {
        const offset: u32 = @intCast(i * 4);
        const low = b.ld(bind.weights, .u32, R(qbase), (if (q5) @as(u32, 48) else 16) + offset, 5);
        const lo = b.band(R(shifted(b, low, shift)), U(0x0f0f0f0f));
        const combined = if (q5) high: {
            const high = b.ld(bind.weights, .u32, R(weights), 16 + offset, 5);
            const upper = b.band(R(shifted(b, high, lane)), U(0x01010101));
            break :high b.bor(R(lo), R(b.shl(R(upper), 4)));
        } else lo;
        for (activations, &dots) |activation, *dot| {
            const aq = b.ld(bind.activation, .u32, R(activation), offset, 5);
            dot.* = b.dot4(.s8u8, R(aq), R(combined), R(dot.*));
        }
    }
    var results: [tokens]V = undefined;
    for (sums, dots, &results) |sum_address, dot, *result| {
        result.* = qkAffine(b, bind, sum_address, dot, d, dmin, sc, mn);
    }
    return results;
}

/// Bindings: GGUF weights, Q8_K bytes, Q8_K scales, Q8_K sums, packed grid,
/// output. Parameters: matrix rows, 256-value blocks per row.
pub fn matrix(storage: kir.Storage, caps: gpu.Caps, format: Format) !kir.Kernel {
    return matrixImpl(storage, caps, format, false, false, false);
}

pub fn matrixExperts(storage: kir.Storage, caps: gpu.Caps, format: Format, comptime down: bool) !kir.Kernel {
    return matrixImpl(storage, caps, format, true, down, true);
}

pub fn matrixIQ2Union(storage: kir.Storage, caps: gpu.Caps, comptime down: bool) !kir.Kernel {
    return matrixExpertUnion(storage, caps, .iq2_xxs, down);
}

/// One grid entry per route, with duplicates assigned to their first entry.
/// A block decodes the expert once for up to four live outputs.
pub fn matrixExpertUnion(storage: kir.Storage, caps: gpu.Caps, comptime format: Format, comptime down: bool) !kir.Kernel {
    return matrixExpertUnionCore(storage, caps, format, down, false, false);
}

/// Reuse a launched block across routing records. Each record has disjoint
/// output storage and keeps its existing exact accumulation order.
pub fn matrixExpertUnionPersistent(storage: kir.Storage, caps: gpu.Caps, comptime format: Format, comptime down: bool) !kir.Kernel {
    return matrixExpertUnionCore(storage, caps, format, down, true, false);
}

/// Walk compact records using a GPU-written limit. The fixed grid needs
/// no indirect launch or command-buffer rewrite for scalar projections.
pub fn matrixExpertUnionCompact(storage: kir.Storage, caps: gpu.Caps, comptime format: Format, comptime down: bool) !kir.Kernel {
    return matrixExpertUnionCore(storage, caps, format, down, true, true);
}

fn matrixExpertUnionCore(storage: kir.Storage, caps: gpu.Caps, comptime format: Format, comptime down: bool, comptime persistent: bool, comptime compact: bool) !kir.Kernel {
    if (caps.subgroup < lanes) return error.Unsupported;
    if (format != .iq1_s and format != .iq1_m and format != .iq2_xxs and format != .iq2_xs) return error.Unsupported;
    var k = common.begin(storage, if (format == .iq2_xxs) "qwen4_iq2_expert_union" else "qwen4_iq1_expert_union", threads);
    var b = Builder.init(&k, caps);
    const bind = Bindings{ .weights = k.binding(), .activation = k.binding(), .scales = k.binding(), .sums = k.binding(), .table = k.binding() };
    const output = k.binding();
    const map = k.binding();
    const grid = if (compact) k.binding() else 0;
    k.param_words = if (persistent and !compact) 5 else 4;
    const t = b.tid(0);
    const lane = b.band(R(t), U(lanes - 1));
    const row = b.add(R(b.mul(R(b.gid(0)), U(rows_per_group))), R(b.shr(R(t), 3)));
    const record_index = if (persistent) b.mov(.u32, R(b.gid(1))) else b.gid(1);
    const record_limit = if (compact) b.ld(grid, .u32, U(0), 4, 5) else if (persistent) b.param(4) else V.none;
    if (persistent) {
        b.loop();
        if (compact) b.brk(b.icmp(.u32, .ge, R(record_index), R(record_limit)));
    }
    const record = b.mul(R(record_index), U(union_record_bytes));
    const slot = b.ld(map, .u32, R(record), 0, 5);
    b.if_(b.icmp(.u32, .ne, R(slot), U(0xffffffff)));
    const count = b.ld(map, .u32, R(record), 4, 5);
    const targets = [_]V{ b.ld(map, .u32, R(record), 8, 5), b.ld(map, .u32, R(record), 12, 5), b.ld(map, .u32, R(record), 16, 5) };
    const rows = b.param(0);
    const blocks = b.param(1);
    const clamped = b.umin(R(row), R(b.sub(R(rows), U(1))));
    const base = b.add(R(b.mul(R(b.mul(R(clamped), R(blocks))), U(format.rawBytes()))), R(b.add(R(b.mul(R(slot), R(b.param(2)))), R(b.param(3)))));
    b.if_(b.icmp(.u32, .eq, R(count), U(1)));
    expertUnionRows(&b, bind, output, row, lane, t, rows, blocks, base, 1, .{targets[0]}, format, down);
    b.else_();
    b.if_(b.icmp(.u32, .eq, R(count), U(2)));
    expertUnionRows(&b, bind, output, row, lane, t, rows, blocks, base, 2, .{ targets[0], targets[1] }, format, down);
    b.else_();
    b.if_(b.icmp(.u32, .eq, R(count), U(3)));
    expertUnionRows(&b, bind, output, row, lane, t, rows, blocks, base, 3, targets, format, down);
    b.else_();
    const fourth = b.ld(map, .u32, R(record), 20, 5);
    expertUnionRows(&b, bind, output, row, lane, t, rows, blocks, base, 4, targets ++ [_]V{fourth}, format, down);
    b.endif();
    b.endif();
    b.endif();
    b.endif();
    if (persistent) {
        b.set(record_index, .iadd, .u32, R(record_index), U(if (compact) compact_union_groups else persistent_union_groups), NO);
        if (!compact) b.brk(b.icmp(.u32, .ge, R(record_index), R(record_limit)));
        b.endloop();
    }
    try k.finish();
    return k;
}

fn expertUnionRows(b: *Builder, bind: Bindings, output: u8, row: V, lane: V, t: V, rows: V, blocks: V, base: V, comptime tokens: usize, targets: [tokens]V, comptime format: Format, comptime down: bool) void {
    var accumulators: [tokens]V = undefined;
    var starts: [tokens]V = undefined;
    for (targets, &accumulators, &starts) |target, *acc, *start| {
        const input_row = if (down) b.band(R(target), U(0xffff)) else b.shr(R(target), 16);
        start.* = b.mul(R(input_row), R(blocks));
        acc.* = b.mov(.f32, F(0));
    }
    const block = b.mov(.u32, U(0));
    b.loop();
    const weights = b.add(R(base), R(b.mul(R(block), U(format.rawBytes()))));
    var input: [tokens]V = undefined;
    var scales: [tokens]V = undefined;
    for (starts, &input, &scales) |start, *activation, *scale| {
        const input_block = b.add(R(block), R(start));
        activation.* = b.add(R(b.shl(R(input_block), 8)), R(b.shl(R(lane), 5)));
        scale.* = b.ld(bind.scales, .f32, R(b.shl(R(input_block), 2)), 0, 5);
    }
    const contributions = switch (format) {
        .iq1_s => iq1GroupTile(b, bind, weights, tokens, input, lane, false),
        .iq1_m => iq1GroupTile(b, bind, weights, tokens, input, lane, true),
        .iq2_xxs => iq2XxsGroupTile(b, bind, weights, tokens, input, lane),
        .iq2_xs => iq2XsGroupTile(b, bind, weights, tokens, input, lane),
        else => unreachable,
    };
    for (accumulators, scales, contributions) |acc, scale, contribution| b.set(acc, .fadd, .f32, R(acc), R(b.fmul(R(scale), R(contribution))), NO);
    b.set(block, .iadd, .u32, R(block), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(block), R(blocks)));
    b.endloop();
    const store = b.pand(b.icmp(.u32, .eq, R(lane), U(0)), b.icmp(.u32, .lt, R(row), R(rows)));
    for (targets, accumulators) |target, acc| {
        const total = b.xorReduce(.fadd, .f32, acc, lanes, t);
        const output_row = b.add(R(row), R(b.mul(R(b.band(R(target), U(0xffff))), R(rows))));
        b.if_(store);
        b.st(output, R(b.shl(R(output_row), 2)), 0, 5, total);
        b.endif();
    }
}

/// Parameters: rows, blocks per input, input stride in blocks, output stride in floats.
pub fn matrixQ5Tile(storage: kir.Storage, caps: gpu.Caps, comptime tokens: usize) !kir.Kernel {
    return matrixQ5TileCore(storage, caps, tokens, false);
}

/// Dispatch independent four-row Q5 panels along grid Y while preserving
/// the original per-channel integer dot and FP32 reduction order.
pub fn matrixQ5Panels(storage: kir.Storage, caps: gpu.Caps, comptime tokens: usize) !kir.Kernel {
    return matrixQ5TileCore(storage, caps, tokens, true);
}

fn matrixQ5TileCore(storage: kir.Storage, caps: gpu.Caps, comptime tokens: usize, comptime panels: bool) !kir.Kernel {
    if (caps.subgroup < lanes or tokens < 2 or tokens > 4) return error.Unsupported;
    var k = common.begin(storage, "qwen4_q5_matrix_tile", threads);
    var b = Builder.init(&k, caps);
    const bind = Bindings{ .weights = k.binding(), .activation = k.binding(), .scales = k.binding(), .sums = k.binding(), .table = k.binding() };
    const output = k.binding();
    k.param_words = 4;
    const rows = b.param(0);
    const blocks = b.param(1);
    const first_token = if (panels) b.mul(R(b.gid(1)), U(@intCast(tokens))) else V.none;
    const t = b.tid(0);
    const lane = b.band(R(t), U(lanes - 1));
    const row = b.add(R(b.mul(R(b.gid(0)), U(rows_per_group))), R(b.shr(R(t), 3)));
    const clamped = b.umin(R(row), R(b.sub(R(rows), U(1))));
    const row_base = b.mul(R(b.mul(R(clamped), R(blocks))), U(Format.q5_k.rawBytes()));
    const block = b.mov(.u32, U(0));
    var accumulators: [tokens]V = undefined;
    for (&accumulators) |*acc| acc.* = b.mov(.f32, F(0));
    b.loop();
    const weights = b.add(R(row_base), R(b.mul(R(block), U(Format.q5_k.rawBytes()))));
    var activations: [tokens]V = undefined;
    var sums: [tokens]V = undefined;
    var scales: [tokens]V = undefined;
    for (0..tokens) |token| {
        const input_block = if (panels)
            b.add(R(block), R(b.mul(R(b.param(2)), R(b.add(R(first_token), U(@intCast(token)))))))
        else if (token == 0) block else b.add(R(block), R(b.mul(R(b.param(2)), U(@intCast(token)))));
        activations[token] = b.add(R(b.shl(R(input_block), 8)), R(b.shl(R(lane), 5)));
        sums[token] = b.add(R(b.shl(R(input_block), 5)), R(b.shl(R(lane), 2)));
        scales[token] = b.ld(bind.scales, .f32, R(b.shl(R(input_block), 2)), 0, 5);
    }
    const contributions = qkGroupTile(&b, bind, weights, tokens, activations, sums, lane, true);
    for (accumulators, scales, contributions) |acc, scale, contribution| b.set(acc, .fadd, .f32, R(acc), R(b.fmul(R(scale), R(contribution))), NO);
    b.set(block, .iadd, .u32, R(block), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(block), R(blocks)));
    b.endloop();
    for (accumulators, 0..) |acc, token| {
        const total = b.xorReduce(.fadd, .f32, acc, lanes, t);
        b.if_(b.pand(b.icmp(.u32, .eq, R(lane), U(0)), b.icmp(.u32, .lt, R(row), R(rows))));
        const output_row = if (panels)
            b.add(R(row), R(b.mul(R(b.param(3)), R(b.add(R(first_token), U(@intCast(token)))))))
        else if (token == 0) row else b.add(R(row), R(b.mul(R(b.param(3)), U(@intCast(token)))));
        b.st(output, R(b.shl(R(output_row), 2)), 0, 5, total);
        b.endif();
    }
    try k.finish();
    return k;
}

/// How a blocked dense kernel divides its work. A thread owns one of the
/// eight lanes of `rows` rows and `tokens` tokens, so each activation word it
/// loads feeds `rows` dot products and each weight word feeds `tokens`.
pub const DenseBlock = struct {
    rows: u32 = 4,
    tokens: u32 = 8,
    threads: u32 = 32,

    pub fn rowsPerGroup(self: DenseBlock) u32 {
        return self.threads / lanes * self.rows;
    }

    /// Whole row blocks and whole token panels only.
    pub fn grid(self: DenseBlock, rows: u32, tokens: u32) ?[3]u32 {
        if (rows % self.rowsPerGroup() != 0 or tokens % self.tokens != 0) return null;
        return .{ tokens / self.tokens, rows / self.rowsPerGroup(), 1 };
    }
};

/// Q4_K in the lane-striped 16-row layout (`matrixPanelsWith` with
/// `tiled_q4` and `q4_lane_weights`): the same bindings, parameters and bits.
pub fn matrixQ4Blocked(storage: kir.Storage, caps: gpu.Caps, comptime block: DenseBlock) !kir.Kernel {
    return denseBlocked(storage, caps, block, false);
}

/// Q5_K as GGUF stores it. Bindings and parameters are `matrixQ5Panels`'s;
/// the grid is `block.grid`.
pub fn matrixQ5Blocked(storage: kir.Storage, caps: gpu.Caps, comptime block: DenseBlock) !kir.Kernel {
    return denseBlocked(storage, caps, block, true);
}

fn denseBlocked(storage: kir.Storage, caps: gpu.Caps, comptime block: DenseBlock, comptime q5: bool) !kir.Kernel {
    const row_count = block.rows;
    const tokens = block.tokens;
    const ahead = 2;
    comptime {
        if (row_count == 0 or 16 % row_count != 0 or tokens == 0 or tokens > 16 or block.threads % lanes != 0) @compileError("unsupported dense block");
        if (!q5 and 16 % block.rowsPerGroup() != 0 and block.rowsPerGroup() % 16 != 0) @compileError("a row group must fit the Q4 stripes");
    }
    if (caps.subgroup < lanes) return error.Unsupported;
    var k = common.begin(storage, if (q5) "qwen4_q5_blocked" else "qwen4_q4_blocked", block.threads);
    var b = Builder.init(&k, caps);
    const W = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    if (q5) _ = k.binding(); // the IQ grid, for one binding order
    const OUT = k.binding();
    k.param_words = if (q5) 4 else common.MatrixParams.WORDS;
    const raw_bytes: u32 = if (q5) Format.q5_k.rawBytes() else Format.q4_k.rawBytes();
    const block_stride: u32 = if (q5) raw_bytes else raw_bytes * 16;
    const blocks = b.param(1);
    const t = b.tid(0);
    const lane = b.band(R(t), U(lanes - 1));
    const lane4 = b.shl(R(lane), 2);
    const row = b.add(R(b.mul(R(b.gid(1)), U(block.rowsPerGroup()))), R(b.mul(R(b.shr(R(t), 3)), U(row_count))));
    const first = b.mul(R(b.gid(0)), U(tokens));

    // One moving weight address per row, one activation address per token.
    var weights: [row_count]V = undefined;
    const row_bytes = if (q5) b.mul(R(blocks), U(raw_bytes)) else b.param(0);
    if (q5) {
        const base = b.mul(R(row), R(row_bytes));
        for (&weights, 0..) |*address, r| address.* = b.add(R(base), R(b.mul(R(row_bytes), U(@intCast(r)))));
    } else {
        const tile = b.mul(R(b.band(R(row), U(~@as(u32, 15)))), R(row_bytes));
        const base = b.add(R(b.param(7)), R(b.add(R(tile), R(b.shl(R(b.band(R(row), U(15))), 4)))));
        for (&weights, 0..) |*address, r| address.* = b.add(R(base), U(@intCast(r * 16)));
    }
    const token_blocks = if (q5) b.param(2) else blocks;
    const first_block = b.mul(R(first), R(token_blocks));
    const aq_lane = b.shl(R(lane), if (q5) 5 else 2);
    const aq_base = if (q5) aq_lane else b.add(R(b.param(8)), R(aq_lane));
    const ad_base = if (q5) U(0) else R(b.param(9));
    const as_base = if (q5) lane4 else b.add(R(b.param(10)), R(lane4));
    var input: [tokens]V = undefined;
    var activation: [tokens]V = undefined;
    for (&input, &activation, 0..) |*index, *address, i| {
        index.* = b.add(R(first_block), R(b.mul(R(token_blocks), U(@intCast(i)))));
        address.* = b.add(R(aq_base), R(b.shl(R(index.*), 8)));
    }
    var sums: [row_count][tokens]V = undefined;
    for (&sums) |*values| for (values) |*sum| {
        sum.* = b.mov(.f32, F(0));
    };
    const position = b.mov(.u32, U(0));
    b.loop();
    const Words = [2][4]V;
    const split = struct {
        fn words(values: [2]V) Words {
            var result: Words = undefined;
            for (&result, values) |*half, value| for (half, 0..) |*word, i| {
                word.* = common.at(value, i);
            };
            return result;
        }
    }.words;
    var header: [row_count]V = undefined;
    var low: [row_count]Words = undefined;
    var high: [row_count]Words = undefined;
    for (weights, 0..) |address, r| {
        header[r] = b.ldv(W, .u32, R(address), 0, 4);
        if (q5) {
            const lows = b.add(R(address), R(b.shl(R(b.shr(R(lane), 1)), 5)));
            low[r] = split(.{ b.ldv(W, .u32, R(lows), 48, 4), b.ldv(W, .u32, R(lows), 64, 4) });
            high[r] = split(.{ b.ldv(W, .u32, R(address), 16, 4), b.ldv(W, .u32, R(address), 32, 4) });
        } else {
            const words = b.ldv(W, .u32, R(b.add(R(address), R(b.shl(R(lane), 8)))), 256, 4);
            low[r] = split(.{ words, words });
        }
    }
    var scale: [tokens]V = undefined;
    var pair: [tokens]V = undefined;
    for (&scale, &pair, input) |*s, *p, index| {
        const at_block = b.add(R(index), R(position));
        s.* = b.ld(AD, .f32, R(b.add(ad_base, R(b.shl(R(at_block), 2)))), 0, 5);
        const both = b.ld(AS, .u32, R(b.add(R(as_base), R(b.shl(R(at_block), 5)))), 0, 5);
        p.* = b.op2(.shr, .i32, R(b.as(.i32, b.op3(.imad, .u32, R(both), U(65536), R(both)))), U(16));
    }
    // GGML's packed six-bit scales and minimums. Q5 lanes are sub-blocks and
    // use one scale; Q4 lanes take four weights of every sub-block.
    const upper = b.icmp(.u32, .ge, R(lane), U(4));
    const byte = b.shl(R(b.band(R(lane), U(3))), 3);
    var scales: [row_count][8]V = undefined;
    var minimum: [row_count]V = undefined;
    for (header, 0..) |words, r| {
        const h1 = common.at(words, 1);
        const h2 = common.at(words, 2);
        const h3 = common.at(words, 3);
        const scale_low = b.band(R(h1), U(0x3f3f3f3f));
        const scale_high = b.bor(R(b.band(R(h3), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h1), 6)), U(0x03030303))), 4)));
        const minimum_low = b.band(R(h2), U(0x3f3f3f3f));
        const minimum_high = b.bor(R(b.band(R(b.shr(R(h3), 4)), U(0x0f0f0f0f))), R(b.shl(R(b.band(R(b.shr(R(h2), 6)), U(0x03030303))), 4)));
        minimum[r] = b.as(.i32, b.bfeU(R(b.sel(.u32, upper, R(minimum_high), R(minimum_low))), R(byte), 8));
        if (q5) {
            scales[r][0] = b.as(.i32, b.bfeU(R(b.sel(.u32, upper, R(scale_high), R(scale_low))), R(byte), 8));
        } else for (&scales[r], 0..) |*value, j| {
            value.* = b.as(.i32, b.bfeU(R(if (j < 4) scale_low else scale_high), U(@intCast(8 * (j % 4))), 8));
        }
    }
    const nibble = b.shl(R(b.band(R(lane), U(1))), 2);
    var dots: [row_count][tokens]V = undefined;
    var words: [8][tokens]V = undefined;
    const load = struct {
        fn group(q: *Builder, binding: u8, addresses: *const [tokens]V, all: *[8][tokens]V, index: usize) void {
            if (index >= 8) return;
            if (q5) {
                if (index % 4 != 0) return;
                for (addresses, 0..) |address, i| {
                    const value = q.ldv(binding, .u32, R(address), @intCast(index * 4), 4);
                    for (0..4) |j| all[index + j][i] = common.at(value, j);
                }
            } else for (addresses, 0..) |address, i| {
                all[index][i] = q.ld(binding, .u32, R(address), @intCast(index * 32), 5);
            }
        }
    }.group;
    for (0..if (q5) 4 else ahead) |j| load(&b, AQ, &activation, &words, j);
    for (0..8) |j| {
        load(&b, AQ, &activation, &words, j + (if (q5) @as(usize, 4) else ahead));
        for (0..row_count) |r| {
            const quantized = if (q5) five: {
                const lo = b.band(R(b.op2(.shr, .u32, R(low[r][j / 4][j % 4]), R(nibble))), U(0x0f0f0f0f));
                const hi = b.band(R(b.op2(.shr, .u32, R(high[r][j / 4][j % 4]), R(lane))), U(0x01010101));
                break :five b.bor(R(lo), R(b.shl(R(hi), 4)));
            } else b.band(R(b.shr(R(low[r][0][j / 2]), @intCast(4 * (j % 2)))), U(0x0f0f0f0f));
            for (0..tokens) |i| {
                const a = R(words[j][i]);
                if (q5) {
                    dots[r][i] = b.dot4(.s8u8, a, R(quantized), if (j == 0) I(0) else R(dots[r][i]));
                } else {
                    const dot = b.dot4(.s8u8, a, R(quantized), I(0));
                    dots[r][i] = if (j == 0) b.imulS(R(dot), R(scales[r][0])) else b.imadS(R(dot), R(scales[r][j]), R(dots[r][i]));
                }
            }
        }
    }
    for (header, 0..) |head, r| {
        const d = b.half(common.at(head, 0), false);
        const dmin = b.half(common.at(head, 0), true);
        for (0..tokens) |i| {
            const dot = if (q5) b.imulS(R(dots[r][i]), R(scales[r][0])) else dots[r][i];
            const affine = b.i2f(b.imulS(R(pair[i]), R(minimum[r])));
            // The two kernels this replaces apply the token scale at
            // different points, and the rounding follows them.
            const value = if (q5)
                b.fmul(R(scale[i]), R(b.fsub(R(b.fmul(R(d), R(b.i2f(dot)))), R(b.fmul(R(dmin), R(affine))))))
            else
                b.fsub(R(b.fmul(R(b.fmul(R(d), R(scale[i]))), R(b.i2f(dot)))), R(b.fmul(R(b.fmul(R(dmin), R(scale[i]))), R(affine))));
            b.set(sums[r][i], .fadd, .f32, R(sums[r][i]), R(value), NO);
        }
    }
    for (weights) |address| b.set(address, .iadd, .u32, R(address), U(block_stride), NO);
    for (activation) |address| b.set(address, .iadd, .u32, R(address), U(256), NO);
    b.set(position, .iadd, .u32, R(position), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(position), R(blocks)));
    b.endloop();
    // Q5 adds its lanes as a butterfly, Q4 in lane order.
    var totals: [row_count][tokens]V = undefined;
    for (&totals, sums) |*results, values| for (results, values) |*total, value| {
        if (q5) {
            total.* = b.xorReduce(.fadd, .f32, value, lanes, t);
        } else {
            var sum = value;
            for (1..lanes) |other| sum = b.fadd(R(sum), R(b.shfl(.xor, value, U(@intCast(other)))));
            total.* = sum;
        }
    };
    b.if_(b.icmp(.u32, .eq, R(lane), U(0)));
    const row4 = b.shl(R(row), 2);
    for (0..tokens) |i| {
        const token = b.add(R(first), U(@intCast(i)));
        const start = if (q5) b.shl(R(b.mul(R(b.param(3)), R(token))), 2) else b.add(R(b.param(11)), R(b.mul(R(b.param(3)), R(token))));
        const address = b.add(R(start), R(row4));
        for (0..row_count) |r| b.st(OUT, R(address), @intCast(r * 4), 5, totals[r][i]);
    }
    b.endif();
    try k.finish();
    return k;
}

fn matrixImpl(storage: kir.Storage, caps: gpu.Caps, format: Format, comptime routed: bool, comptime down: bool, comptime vector_q4: bool) !kir.Kernel {
    if (caps.subgroup < lanes) return error.Unsupported;
    var k = common.begin(storage, "qwen4_lowbit_matrix", threads);
    var b = Builder.init(&k, caps);
    const bind = Bindings{ .weights = k.binding(), .activation = k.binding(), .scales = k.binding(), .sums = k.binding(), .table = k.binding() };
    const output = k.binding();
    const routes = if (routed) k.binding() else 0;
    k.param_words = if (routed) 6 else 2;
    const rows = b.param(0);
    const blocks = b.param(1);
    const t = b.tid(0);
    const lane = b.band(R(t), U(lanes - 1));
    const row = b.add(R(b.mul(R(b.gid(0)), U(rows_per_group))), R(b.shr(R(t), 3)));
    const clamped = b.umin(R(row), R(b.sub(R(rows), U(1))));
    // IQ blocks are two-byte aligned. Their weight operands are byte or
    // halfword loads, so the GGUF block stride needs no padding.
    const stride = format.rawBytes();
    const expert = if (routed) b.gid(1) else V.none;
    const token = if (routed) b.gid(2) else V.none;
    const expert_index = if (routed) b.add(R(expert), R(b.mul(R(token), R(b.param(5))))) else V.none;
    const flags = if (routed) b.param(4) else V.none;
    const output_expert = if (routed) b.sel(.u32, b.icmp(.u32, .ne, R(b.band(R(flags), U(2))), U(0)),
        R(expert_index), R(b.add(R(expert_index), R(token)))) else V.none;
    const row_offset = b.mul(R(b.mul(R(clamped), R(blocks))), U(stride));
    const row_base = if (routed) base: {
        const routed_slot = b.ld(routes, .u32, R(b.shl(R(expert_index), 2)), 0, 5);
        const slot = b.sel(.u32, b.icmp(.u32, .ne, R(b.band(R(flags), U(1))), U(0)), R(expert), R(routed_slot));
        break :base b.add(R(row_offset), R(b.add(R(b.mul(R(slot), R(b.param(2)))), R(b.param(3)))));
    } else row_offset;
    const activation_block = if (routed) b.mul(R(if (down) output_expert else token), R(blocks)) else V.none;
    const block = b.mov(.u32, U(0));
    const acc = b.mov(.f32, F(0));
    b.loop();
    const weights = b.add(R(row_base), R(b.mul(R(block), U(stride))));
    const input_block = if (routed) b.add(R(block), R(activation_block)) else block;
    const activation = b.add(R(b.shl(R(input_block), 8)), R(b.shl(R(lane), 5)));
    const sums = b.add(R(b.shl(R(input_block), 5)), R(b.shl(R(lane), 2)));
    const scale = b.ld(bind.scales, .f32, R(b.shl(R(input_block), 2)), 0, 5);
    const contribution = switch (format) {
        .iq1_s => iq1Group(&b, bind, weights, activation, lane, false),
        .iq1_m => iq1Group(&b, bind, weights, activation, lane, true),
        .iq2_xxs => iq2XxsGroupTile(&b, bind, weights, 1, .{activation}, lane)[0],
        .iq2_xs => iq2XsGroupTile(&b, bind, weights, 1, .{activation}, lane)[0],
        .q4_k => if (vector_q4) q4GroupVector(&b, bind, weights, activation, sums, lane) else qkGroup(&b, bind, weights, activation, sums, lane, false),
        .q5_k => qkGroup(&b, bind, weights, activation, sums, lane, true),
    };
    b.set(acc, .fadd, .f32, R(acc), R(b.fmul(R(scale), R(contribution))), NO);
    b.set(block, .iadd, .u32, R(block), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(block), R(blocks)));
    b.endloop();
    const total = b.xorReduce(.fadd, .f32, acc, lanes, t);
    b.if_(b.pand(b.icmp(.u32, .eq, R(lane), U(0)), b.icmp(.u32, .lt, R(row), R(rows))));
    const output_row = if (routed) b.add(R(row), R(b.mul(R(output_expert), R(rows)))) else row;
    b.st(output, R(b.shl(R(output_row), 2)), 0, 5, total);
    b.endif();
    try k.finish();
    return k;
}


test "vector Q4 experts preserve scalar gate and down reductions" {
    const std = @import("std");
    const rows = 17;
    const blocks = 3;
    const stride = rows * blocks * 144 + 16;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{.insts = &Memory.instructions, .tys = &Memory.types};
    const caps = gpu.interp_caps;
    var weights: [3 * stride]u8 align(16) = undefined;
    for (&weights, 0..) |*byte, i| byte.* = @truncate(i * 37 + i / 11);
    for (0..3) |expert| for (0..rows * blocks) |block| {
        const offset = expert * stride + 16 + block * 144;
        std.mem.writeInt(u16, weights[offset..][0..2], 0x2800, .little);
        std.mem.writeInt(u16, weights[offset + 2..][0..2], 0x2c00, .little);
    };
    var activation: [3 * blocks * 256]i8 align(16) = undefined;
    for (&activation, 0..) |*byte, i| byte.* = @intCast(@as(i32, @intCast((i * 23) % 251)) - 125);
    var scales: [3 * blocks]f32 align(16) = undefined;
    for (&scales, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i + 3)) / 64;
    var sums: [3 * blocks * 16]i16 align(16) = undefined;
    for (&sums, 0..) |*value, i| {
        value.* = 0;
        for (activation[i * 16 ..][0..16]) |byte| value.* += byte;
    }
    var routes = [_]u32{ 2, 0, 1 };
    var dummy: [1]u64 = .{0};
    var expected: [3 * rows]u32 align(16) = undefined;
    var actual: [3 * rows]u32 align(16) = undefined;
    var trap: gpu.interp.Trap = .{};
    inline for (.{false, true}) |down| {
        inline for (.{false, true}) |vector| {
            const kernel = try matrixImpl(storage, caps, .q4_k, true, down, vector);
            var work = gpu.Work.init(&Memory.work);
            _ = try gpu.interp.runKernel(&kernel, caps, .{groups(rows)[0], 3, 1}, &.{
                &weights, std.mem.asBytes(&activation), std.mem.asBytes(&scales), std.mem.asBytes(&sums),
                std.mem.asBytes(&dummy), std.mem.asBytes(if (vector) &actual else &expected), std.mem.asBytes(&routes),
            }, &.{rows, blocks, stride, 16, 0, 3}, &work, &trap);
        }
        try std.testing.expectEqualSlices(u32, &expected, &actual);
    }
}

test "Q5 four-row panels preserve separated projection output bits" {
    const std = @import("std");
    const rows = 17;
    const blocks = 3;
    const tokens = 8;
    const stride = rows + 2;
    const Memory = struct {
        var instructions: [16384]kir.Inst = undefined;
        var types: [16384]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{.insts = &Memory.instructions, .tys = &Memory.types};
    const caps = gpu.interp_caps;
    var weights: [rows * blocks * 176]u8 align(16) = undefined;
    for (&weights, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    for (0..rows * blocks) |i| {
        const base = i * 176;
        std.mem.writeInt(u16, weights[base..][0..2], @as(u16, @bitCast(@as(f16, 0.125))), .little);
        std.mem.writeInt(u16, weights[base+2..][0..2], @as(u16, @bitCast(@as(f16, 0.0625))), .little);
    }
    var activation: [tokens * blocks * 256]i8 align(16) = undefined;
    for (&activation, 0..) |*byte, i| byte.* = @intCast(@as(i32, @intCast((i * 23) % 251)) - 125);
    var scales: [tokens * blocks]f32 align(16) = undefined;
    for (&scales, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i+3)) / 64;
    var sums: [tokens * blocks * 16]i16 align(16) = undefined;
    for (&sums, 0..) |*value, i| {
        var sum: i16 = 0;
        for (activation[i*16 ..][0..16]) |byte| sum += byte;
        value.* = sum;
    }
    var dummy: [1]u64 = .{0};
    var expected: [tokens * stride]u32 align(16) = @splat(0x7fc00000);
    var actual: [tokens * stride]u32 align(16) = @splat(0x7fc00000);
    const tile = try matrixQ5Tile(storage, caps, 4);
    var trap: gpu.interp.Trap = .{};
    for (0..tokens/4) |i| {
        var work = gpu.Work.init(&Memory.work);
        _ = try gpu.interp.runKernel(&tile,caps,groups(rows),&.{
            &weights, std.mem.sliceAsBytes(activation[i*4*blocks*256..]), std.mem.sliceAsBytes(scales[i*4*blocks..]),
            std.mem.sliceAsBytes(sums[i*4*blocks*16..]), std.mem.asBytes(&dummy), std.mem.sliceAsBytes(expected[i*4*stride..]),
        }, &.{rows,blocks,blocks,stride}, &work, &trap);
    }
    const panels = try matrixQ5Panels(storage,caps,4);
    var work = gpu.Work.init(&Memory.work);
    _ = try gpu.interp.runKernel(&panels,caps,.{groups(rows)[0],tokens/4,1},&.{
        &weights,std.mem.asBytes(&activation),std.mem.asBytes(&scales),std.mem.asBytes(&sums),
        std.mem.asBytes(&dummy),std.mem.asBytes(&actual),
    },&.{rows,blocks,blocks,stride},&work,&trap);
    try std.testing.expectEqualSlices(u32,&expected,&actual);
}

test "blocked dense kernels keep every bit of the one-row kernels" {
    const std = @import("std");
    const rows = 64;
    const blocks = 3;
    const tokens = 24;
    const Memory = struct {
        var instructions: [32768]kir.Inst = undefined;
        var types: [32768]kir.Ty = undefined;
        var other_instructions: [32768]kir.Inst = undefined;
        var other_types: [32768]kir.Ty = undefined;
        var work: [16 << 20]u8 align(64) = undefined;
        var weights: [rows * blocks * 176]u8 align(16) = undefined;
        var activation: [tokens * blocks * 256]i8 align(16) = undefined;
        var sums: [tokens * blocks * 16]i16 align(16) = undefined;
        var expected: [tokens * rows]u32 align(16) = undefined;
        var actual: [tokens * rows]u32 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const other: kir.Storage = .{ .insts = &Memory.other_instructions, .tys = &Memory.other_types };
    const caps = gpu.interp_caps;
    var random = std.Random.DefaultPrng.init(0x5134);
    for (&Memory.activation) |*value| value.* = @intCast(random.random().intRangeAtMost(i16, -127, 127));
    for (&Memory.sums, 0..) |*value, i| {
        var sum: i16 = 0;
        for (Memory.activation[i * 16 ..][0..16]) |x| sum += x;
        value.* = sum;
    }
    var scales: [tokens * blocks]f32 align(16) = undefined;
    for (&scales) |*value| value.* = random.random().float(f32) / 7;
    var dummy: [1]u64 align(16) = .{0};
    inline for (.{ false, true }) |q5| {
        const raw: usize = if (q5) 176 else 144;
        random.random().bytes(&Memory.weights);
        for (0..rows * blocks) |i| {
            // The striped layout keeps sixteen rows' headers together.
            const at_header = if (q5) i * raw else i / (16 * blocks) * 16 * blocks * raw + ((i / 16) % blocks) * 16 * raw + (i % 16) * 16;
            const d: f16 = @floatCast(random.random().float(f32) / 90);
            const dmin: f16 = @floatCast(random.random().float(f32) / 60);
            std.mem.writeInt(u16, Memory.weights[at_header..][0..2], @bitCast(d), .little);
            std.mem.writeInt(u16, Memory.weights[at_header + 2 ..][0..2], @bitCast(dmin), .little);
        }
        const weights = Memory.weights[0 .. rows * blocks * raw];
        @memset(&Memory.expected, 0x7fc00000);
        var trap: gpu.interp.Trap = .{};
        var work = gpu.Work.init(&Memory.work);
        const q5_params = [_]u32{ rows, blocks, blocks, rows };
        const q4_params = (common.MatrixParams{ .row_bytes = blocks * 144, .blocks = blocks, .rows = rows, .out_stride = rows * 4 }).words(.q4_k);
        if (q5) {
            const reference = try matrixQ5Panels(storage, caps, 4);
            _ = try gpu.interp.runKernel(&reference, caps, .{ groups(rows)[0], tokens / 4, 1 }, &.{
                weights, std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), std.mem.asBytes(&Memory.sums), std.mem.asBytes(&dummy), std.mem.asBytes(&Memory.expected),
            }, &q5_params, &work, &trap);
        } else {
            const layout = common.Layout{ .lanes = 4, .threads = 64, .tiled_q4 = true, .q4_lane_weights = true };
            const reference = try common.matrixPanelsWith(storage, caps, layout, .q4_k, 8, false);
            _ = try gpu.interp.runKernel(&reference, caps, .{ tokens / 8, common.matrixGroupsWith(layout, rows)[0], 1 }, &.{
                weights, std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), std.mem.asBytes(&Memory.sums), std.mem.asBytes(&Memory.expected),
            }, &q4_params, &work, &trap);
        }
        inline for (.{ DenseBlock{ .rows = 4, .tokens = 8, .threads = 128 }, DenseBlock{ .rows = 4, .tokens = 6, .threads = 64 } }) |shape| {
            @memset(&Memory.actual, 0x7fc00000);
            work = gpu.Work.init(&Memory.work);
            const kernel = if (q5) try matrixQ5Blocked(other, caps, shape) else try matrixQ4Blocked(other, caps, shape);
            const grid = shape.grid(rows, tokens).?;
            if (q5) {
                _ = try gpu.interp.runKernel(&kernel, caps, grid, &.{
                    weights, std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), std.mem.asBytes(&Memory.sums), std.mem.asBytes(&dummy), std.mem.asBytes(&Memory.actual),
                }, &q5_params, &work, &trap);
            } else {
                _ = try gpu.interp.runKernel(&kernel, caps, grid, &.{
                    weights, std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), std.mem.asBytes(&Memory.sums), std.mem.asBytes(&Memory.actual),
                }, &q4_params, &work, &trap);
            }
            try std.testing.expectEqualSlices(u32, &Memory.expected, &Memory.actual);
        }
    }
}

test "tensor-core projections agree with the integer kernels to rounding" {
    const std = @import("std");
    const rows = 32;
    const blocks = 2;
    const tokens = 32;
    const Memory = struct {
        var instructions: [32768]kir.Inst = undefined;
        var types: [32768]kir.Ty = undefined;
        var work: [16 << 20]u8 align(64) = undefined;
        var weights: [rows * blocks * 176]u8 align(16) = undefined;
        var activation: [tokens * blocks * 256]i8 align(16) = undefined;
        var sums: [tokens * blocks * 16]i16 align(16) = undefined;
        var fragments: [tokens * blocks * tensor.packed_block]u8 align(16) = undefined;
        var expected: [tokens * rows]f32 align(16) = undefined;
        var actual: [tokens * rows]f32 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const caps = gpu.interp_caps;
    var random = std.Random.DefaultPrng.init(0x7e45);
    for (&Memory.activation) |*value| value.* = @intCast(random.random().intRangeAtMost(i16, -127, 127));
    for (&Memory.sums, 0..) |*value, i| {
        var sum: i16 = 0;
        for (Memory.activation[i * 16 ..][0..16]) |x| sum += x;
        value.* = sum;
    }
    var scales: [tokens * blocks]f32 align(16) = undefined;
    for (&scales) |*value| value.* = (random.random().float(f32) + 0.2) / 60;
    var dummy: [1]u64 align(16) = .{0};
    var trap: gpu.interp.Trap = .{};
    var work = gpu.Work.init(&Memory.work);
    const pack = try tensor.packActivations(storage, caps);
    _ = try gpu.interp.runKernel(&pack, caps, .{ blocks, tokens, 1 }, &.{ std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), &Memory.fragments }, &.{blocks}, &work, &trap);
    inline for (.{ false, true }) |q5| {
        const raw: usize = if (q5) 176 else 144;
        random.random().bytes(&Memory.weights);
        for (0..rows * blocks) |i| {
            const at_header = if (q5) i * raw else i / (16 * blocks) * 16 * blocks * raw + ((i / 16) % blocks) * 16 * raw + (i % 16) * 16;
            std.mem.writeInt(u16, Memory.weights[at_header..][0..2], @bitCast(@as(f16, @floatCast(random.random().float(f32) / 90))), .little);
            std.mem.writeInt(u16, Memory.weights[at_header + 2 ..][0..2], @bitCast(@as(f16, @floatCast(random.random().float(f32) / 60))), .little);
        }
        const weights = Memory.weights[0 .. rows * blocks * raw];
        const shape = DenseBlock{ .rows = 4, .tokens = 8, .threads = 32 };
        const small = DenseBlock{ .rows = 4, .tokens = 4, .threads = 32 };
        work = gpu.Work.init(&Memory.work);
        if (q5) {
            const reference = try matrixQ5Blocked(storage, caps, small);
            _ = try gpu.interp.runKernel(&reference, caps, small.grid(rows, tokens).?, &.{
                weights, std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), std.mem.asBytes(&Memory.sums), std.mem.asBytes(&dummy), std.mem.asBytes(&Memory.expected),
            }, &.{ rows, blocks, blocks, rows }, &work, &trap);
        } else {
            const reference = try matrixQ4Blocked(storage, caps, shape);
            _ = try gpu.interp.runKernel(&reference, caps, shape.grid(rows, tokens).?, &.{
                weights, std.mem.asBytes(&Memory.activation), std.mem.asBytes(&scales), std.mem.asBytes(&Memory.sums), std.mem.asBytes(&Memory.expected),
            }, &(common.MatrixParams{ .row_bytes = blocks * 144, .blocks = blocks, .rows = rows, .out_stride = rows * 4 }).words(.q4_k), &work, &trap);
        }
        const kernel = try tensor.dense(storage, caps, if (q5) .q5_k else .q4_striped, .{ .row_tiles = 2, .panels = 4 });
        @memset(&Memory.actual, std.math.nan(f32));
        work = gpu.Work.init(&Memory.work);
        _ = try gpu.interp.runKernel(&kernel, caps, .{ 1, 1, 1 }, &.{ weights, &Memory.fragments, std.mem.asBytes(&Memory.actual) }, &.{ blocks, rows }, &work, &trap);
        var energy: f64 = 0;
        var difference: f64 = 0;
        for (Memory.expected, Memory.actual) |x, y| {
            energy += @as(f64, x) * x;
            difference += (@as(f64, x) - y) * (@as(f64, x) - y);
        }
        try std.testing.expect(difference < energy * 1e-6);
    }
}

test "tensor-core Q8 projection agrees with its weights, any number of rows" {
    const std = @import("std");
    const rows = 20;
    const tokens = 32;
    const Memory = struct {
        var instructions: [32768]kir.Inst = undefined;
        var types: [32768]kir.Ty = undefined;
        var work: [16 << 20]u8 align(64) = undefined;
        var weights: [rows * 2 * 1088]u8 align(16) = undefined;
        var activation: [tokens * 2048]i8 align(16) = undefined;
        var scales: [tokens * 64]f32 align(16) = undefined;
        var fragments: [tokens * 4096]u8 align(16) = undefined;
        var actual: [tokens * rows + 1]f32 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const caps = gpu.interp_caps;
    var random = std.Random.DefaultPrng.init(0x7e47);
    random.random().bytes(&Memory.weights);
    random.random().bytes(std.mem.sliceAsBytes(&Memory.activation));
    for (&Memory.scales) |*x| x.* = random.random().float(f32) / 60;
    for (0..rows * 2) |chunk| for (0..32) |i|
        std.mem.writeInt(u16, Memory.weights[chunk * 1088 + i * 2 ..][0..2], @bitCast(@as(f16, @floatCast(random.random().float(f32) / 90))), .little);
    var trap: gpu.interp.Trap = .{};
    var work = gpu.Work.init(&Memory.work);
    const pack = try tensor.packActivationsQ8(storage, caps);
    _ = try gpu.interp.runKernel(&pack, caps, .{ 8, tokens, 1 }, &.{ std.mem.sliceAsBytes(&Memory.activation), std.mem.asBytes(&Memory.scales), &Memory.fragments }, &.{8}, &work, &trap);
    const kernel = try tensor.denseQ8(storage, caps, 4);
    @memset(&Memory.actual, 7);
    work = gpu.Work.init(&Memory.work);
    _ = try gpu.interp.runKernel(&kernel, caps, tensor.q8Grid(rows, tokens, 4).?, &.{ &Memory.weights, &Memory.fragments, std.mem.asBytes(&Memory.actual) }, &.{ 2, rows, rows }, &work, &trap);
    var energy: f64 = 0;
    var difference: f64 = 0;
    for (0..tokens) |token| for (0..rows) |row| {
        var sum: f64 = 0;
        for (0..2048) |i| {
            const chunk = Memory.weights[(row * 2 + i / 1024) * 1088 ..];
            const block = (i % 1024) / 32;
            const d: f16 = @bitCast(std.mem.readInt(u16, chunk[block * 2 ..][0..2], .little));
            const w: i8 = @bitCast(chunk[64 + (i % 32) / 4 * 128 + block * 4 + i % 4]);
            sum += @as(f64, d) * @as(f64, @floatFromInt(w)) * Memory.scales[token * 64 + i / 32] * @as(f64, @floatFromInt(Memory.activation[token * 2048 + i]));
        }
        energy += sum * sum;
        difference += (sum - Memory.actual[token * rows + row]) * (sum - Memory.actual[token * rows + row]);
    };
    try std.testing.expect(difference < energy * 1e-6);
    try std.testing.expectEqual(@as(f32, 7), Memory.actual[tokens * rows]);
}

test "tensor-core experts agree with the dequantized weights" {
    const std = @import("std");
    const rows = 24;
    const T = tensor;
    const plan = T.Plan{ .rows = rows };
    const present = [_]u32{ 3, 7, 200, 255 };
    const Memory = struct {
        var instructions: [32768]kir.Inst = undefined;
        var types: [32768]kir.Ty = undefined;
        var work: [32 << 20]u8 align(64) = undefined;
        var weights: [256 * (12288 * 74 + 16)]u8 align(16) = undefined;
        var input: [rows * 2048]f32 align(16) = undefined;
        var input16: [rows * 2048]u16 align(16) = undefined;
        var inner: [plan.slotCount() * 512]f32 align(16) = undefined;
        var inner16: [plan.slotCount() * 512]f16 align(16) = undefined;
        var output: [plan.routes() * 2048]f32 align(16) = undefined;
        var plan_bytes: [plan.bytes()]u8 align(16) = undefined;
        var table: [(2048 + 128) * 8]u16 align(16) = undefined;
        var row: [2048]f32 = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const caps = gpu.interp_caps;
    var random = std.Random.DefaultPrng.init(0x7e46);
    for (&Memory.input) |*x| x.* = random.random().floatNorm(f32);
    var routes: [rows * 8]u32 align(16) = undefined;
    // (one expert that every row takes, others by few or none)
    for (0..rows) |r| for (0..8) |e| {
        routes[r * 8 + e] = if (e == 0) 7 else if (e == 1 and r < 9) 255 else if (e == 2) 200 else 3;
    };
    var trap: gpu.interp.Trap = .{};
    const Run = struct {
        fn go(kernel: kir.Kernel, grid: [3]u32, buffers: []const []u8, words: []const u32, t: *gpu.interp.Trap) !void {
            var work = gpu.Work.init(&Memory.work);
            _ = try gpu.interp.runKernel(&kernel, gpu.interp_caps, grid, buffers, words, &work, t);
        }
    };
    const P: []u8 = &Memory.plan_bytes;
    const S = std.mem.asBytes(&routes);
    try Run.go(try T.planClear(storage, caps), .{ 1, 1, 1 }, &.{P}, &.{}, &trap);
    try Run.go(try T.planCount(storage, caps, plan), .{ 1, 1, 1 }, &.{ S, P }, &.{rows * 8}, &trap);
    try Run.go(try T.planLayout(storage, caps, plan), .{ 1, 1, 1 }, &.{P}, &.{}, &trap);
    try Run.go(try T.planSlots(storage, caps, plan), .{ 1, 1, 1 }, &.{ S, P }, &.{rows * 8}, &trap);
    try Run.go(try T.roundActivations(storage, caps, false), .{ 8, rows, 1 }, &.{ std.mem.asBytes(&Memory.input), std.mem.asBytes(&Memory.input16) }, &.{ 8, 2048 * 4 }, &trap);
    const grids: *const [8]u32 = @ptrCast(@alignCast(P[0..32]));
    inline for ([_]T.IqFormat{ .iq1_s, .iq1_m, .iq2_xxs, .iq2_xs }, [_]u32{ 19, 29, 16, 17 }) |format, kind| {
        const raw = comptime format.rawBytes();
        const gate_bytes = 1024 * 8 * raw;
        const stride = std.mem.alignForward(usize, gate_bytes + 2048 * 2 * raw, 16);
        for (present) |e| {
            const bytes = Memory.weights[e * stride ..][0..stride];
            random.random().bytes(bytes);
            var at: usize = 0;
            while (at + raw <= gate_bytes + 2048 * 2 * raw) : (at += raw) {
                const d: u16 = @bitCast(@as(f16, @floatCast(0.001 + random.random().float(f32) / 200)));
                if (format == .iq1_m) {
                    for (0..4) |i| {
                        const old = std.mem.readInt(u16, bytes[at + 48 + i * 2 ..][0..2], .little);
                        std.mem.writeInt(u16, bytes[at + 48 + i * 2 ..][0..2], (old & 0xfff) | (((d >> @intCast(i * 4)) & 15) << 12), .little);
                    }
                } else std.mem.writeInt(u16, bytes[at..][0..2], d, .little);
            }
        }
        T.table(format, Memory.table[0 .. format.tableBytes() / 2]);
        const weights: []u8 = Memory.weights[0 .. 256 * stride];
        const codebook: []u8 = std.mem.sliceAsBytes(Memory.table[0 .. format.tableBytes() / 2]);
        @memset(&Memory.output, std.math.nan(f32));
        try Run.go(try T.expertGate(storage, caps, format, plan), grids[0..3].*, &.{ weights, std.mem.asBytes(&Memory.input16), codebook, P, std.mem.asBytes(&Memory.inner) }, &.{ @intCast(stride), rows - 1 }, &trap);
        try Run.go(try T.roundActivations(storage, caps, false), .{ 2, grids[1] * 32, 1 }, &.{ std.mem.asBytes(&Memory.inner), std.mem.asBytes(&Memory.inner16) }, &.{ 2, 512 * 4 }, &trap);
        try Run.go(try T.expertDown(storage, caps, format, plan), grids[4..7].*, &.{ weights, std.mem.asBytes(&Memory.inner16), codebook, P, std.mem.asBytes(&Memory.output) }, &.{ @intCast(stride), gate_bytes }, &trap);
        // Two routes, by the host: gate, up, swiglu, down.
        for ([_]usize{ 1, 23 * 8 + 3 }) |route| {
            const bytes = weights[routes[route] * stride ..];
            const x = Memory.input16[route / 8 * 2048 ..][0..2048];
            var inner: [512]f32 = undefined;
            var pair: [1024]f32 = undefined;
            for (&pair, 0..) |*y, r| {
                try @import("quantized_linear").dequantizeGgml(&Memory.row, bytes[r * 8 * raw ..][0 .. 8 * raw], kind);
                y.* = 0;
                for (Memory.row, x) |w, v| y.* += w * @as(f16, @bitCast(v));
            }
            for (&inner, 0..) |*y, i| y.* = pair[i] / (1 + @exp(-pair[i])) * pair[512 + i];
            var energy: f64 = 0;
            var difference: f64 = 0;
            for (0..2048) |r| {
                try @import("quantized_linear").dequantizeGgml(Memory.row[0..512], bytes[gate_bytes + r * 2 * raw ..][0 .. 2 * raw], kind);
                var y: f32 = 0;
                for (Memory.row[0..512], inner) |w, v| y += w * v;
                energy += @as(f64, y) * y;
                difference += std.math.pow(f64, y - Memory.output[route * 2048 + r], 2);
            }
            // (the Q8 rounding of the inner activations is most of it)
            try std.testing.expect(difference < energy * 1e-3);
        }
        // Every route has its result.
        for (0..rows * 8) |route| try std.testing.expect(!std.math.isNan(Memory.output[route * 2048 + 2047]));
        // A record writes its own expert's slots and no others. Expert 3's
        // five records and 7's one, of three panels, run without 200's.
        @memset(&Memory.output, std.math.nan(f32));
        @memset(&Memory.inner, std.math.nan(f32));
        try Run.go(try T.expertGate(storage, caps, format, plan), .{ grids[0], 6, 1 }, &.{ weights, std.mem.asBytes(&Memory.input16), codebook, P, std.mem.asBytes(&Memory.inner) }, &.{ @intCast(stride), rows - 1 }, &trap);
        try Run.go(try T.expertDown(storage, caps, format, plan), .{ grids[4], 6, 1 }, &.{ weights, std.mem.asBytes(&Memory.inner16), codebook, P, std.mem.asBytes(&Memory.output) }, &.{ @intCast(stride), gate_bytes }, &trap);
        for (0..20 * 8) |slot| try std.testing.expect(!std.math.isNan(Memory.inner[slot * 512]));
        for (20 * 8..plan.slotCount()) |slot| try std.testing.expect(std.math.isNan(Memory.inner[slot * 512]));
        for (routes, 0..) |e, route| try std.testing.expectEqual(e == 3 or e == 7, !std.math.isNan(Memory.output[route * 2048]));
    }
}

test "IQ2 sign bits on the unsigned grid match the signed codebook" {
    const std = @import("std");
    const quant = @import("quantized_linear");
    // Group g uses sign pattern g % 128, so 128 rows of 8 groups cover every
    // pattern with eight grids each. Unit scales keep the sums exact.
    const rows = 128;
    const Memory = struct {
        var instructions: [8192]kir.Inst = undefined;
        var types: [8192]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var table: [65536]u64 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    var activation: [256]i8 align(16) = undefined;
    for (&activation, 0..) |*value, i| value.* = @intCast(@as(i32, @intCast((i * 83) % 255)) - 127);
    var scale = [_]f32{1};
    var sums = [_]u32{0};
    inline for (.{ Format.iq2_xxs, Format.iq2_xs }) |format| {
        const xs = format == .iq2_xs;
        const table = if (xs) Memory.table[0..65536] else Memory.table[0..32768];
        try quant.packIqCodebook(if (xs) .iq2_xs else .iq2_xxs, table);
        const raw = comptime format.rawBytes();
        var weights: [rows * raw]u8 align(16) = @splat(0);
        var expected: [rows]f32 align(16) = undefined;
        for (0..rows) |row| {
            const block = weights[row * raw ..][0..raw];
            block[1] = 0x3c; // 1.0 as a half
            var total: i32 = 0;
            for (0..8) |lane| {
                const scales = (row + lane) % 16;
                var signs: u32 = @intCast(scales << 28);
                for (0..4) |chunk| {
                    const sign = (row + lane * 31 + chunk * 67) % 128;
                    const grid = (row * 37 + lane * 4 + chunk) % if (xs) 512 else 256;
                    if (xs) {
                        std.mem.writeInt(u16, block[2 + lane * 8 + chunk * 2 ..][0..2], @intCast((sign << 9) | grid), .little);
                    } else {
                        block[2 + lane * 8 + chunk] = @intCast(grid);
                        signs |= @intCast(sign << @intCast(chunk * 7));
                    }
                    const entry: [8]i8 = @bitCast(table[(sign << (if (xs) 9 else 8)) | grid]);
                    var dot: i32 = 0;
                    for (entry, activation[lane * 32 + chunk * 8 ..][0..8]) |w, x| dot += @as(i32, w) * x;
                    total += dot * @as(i32, @intCast(2 * scales + 1));
                }
                if (xs) block[66 + lane] = @intCast(scales * 17) else std.mem.writeInt(u32, block[2 + lane * 8 + 4 ..][0..4], signs, .little);
            }
            expected[row] = @as(f32, @floatFromInt(total)) * 0.125;
        }
        var actual: [rows]f32 align(16) = @splat(0);
        const kernel = try matrix(storage, caps, format);
        var work = gpu.Work.init(&Memory.work);
        var trap: gpu.interp.Trap = .{};
        _ = try gpu.interp.runKernel(&kernel, caps, groups(rows), &.{
            &weights, std.mem.asBytes(&activation), std.mem.asBytes(&scale), std.mem.asBytes(&sums), std.mem.sliceAsBytes(table), std.mem.asBytes(&actual),
        }, &.{ rows, 1 }, &work, &trap);
        try std.testing.expectEqualSlices(f32, &expected, &actual);
    }
}

test "IQ expert union preserves scalar output bits with two to four rows" {
    const std = @import("std");
    const rows = 17;
    const blocks = 2;
    const tokens = union_targets;
    const Memory = struct {
        var instructions: [16384]kir.Inst = undefined;
        var types: [16384]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var table: [65536]u64 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    for (&Memory.table, 0..) |*entry, i| {
        entry.* = @as(u64, @intCast(i % 29 + 114)) * 0x0101010101010101;
    }
    var activations: [tokens * blocks * 256]i8 align(16) = undefined;
    for (&activations, 0..) |*value, i| value.* = @intCast(@as(i32, @intCast((i * 19) % 233)) - 116);
    var scales: [tokens * blocks]f32 align(16) = undefined;
    for (&scales, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i + 3)) / 64.0;
    var sums: [1]u32 = .{0};
    var slots: [tokens]u32 = @splat(0);
    var map: [union_record_bytes / 4]u32 = .{ 0, 0, 0, 0x10001, 0x20002, 0x30003 };
    var trap: gpu.interp.Trap = .{};
    inline for (.{ Format.iq1_s, Format.iq1_m, Format.iq2_xs, Format.iq2_xxs }) |format| {
        const raw_bytes = comptime format.rawBytes();
        var weights: [rows * blocks * raw_bytes]u8 align(16) = undefined;
        for (&weights, 0..) |*value, i| value.* = @truncate(i *% 37 +% 11);
        for (0..rows * blocks) |block| {
            const at = block * raw_bytes;
            if (format != .iq1_m) {
                weights[at] = 0;
                weights[at + 1] = 0x3c;
            } else {
                weights[at + 49] &= 15;
                weights[at + 51] &= 15;
                weights[at + 53] = (weights[at + 53] & 15) | 0xc0;
                weights[at + 55] = (weights[at + 55] & 15) | 0x30;
            }
        }
        inline for (.{ false, true }) |down| {
            for (2..tokens + 1) |count| {
                var expected: [tokens * rows]u32 align(16) = @splat(0);
                var actual: [tokens * rows]u32 align(16) = @splat(0);
                map[1] = @intCast(count);
                var work = gpu.Work.init(&Memory.work);
                const scalar = try matrixExperts(storage, caps, format, down);
                const grid = groups(rows);
                _ = try gpu.interp.runKernel(&scalar, caps, .{ grid[0], 1, @intCast(count) }, &.{
                    &weights, std.mem.asBytes(&activations), std.mem.asBytes(&scales), std.mem.asBytes(&sums),
                    std.mem.asBytes(&Memory.table), std.mem.asBytes(&expected), std.mem.asBytes(&slots),
                }, &.{ rows, blocks, weights.len, 0, 2, 1 }, &work, &trap);
                work = gpu.Work.init(&Memory.work);
                const shared = try matrixExpertUnion(storage, caps, format, down);
                _ = try gpu.interp.runKernel(&shared, caps, grid, &.{
                    &weights, std.mem.asBytes(&activations), std.mem.asBytes(&scales), std.mem.asBytes(&sums),
                    std.mem.asBytes(&Memory.table), std.mem.asBytes(&actual), std.mem.asBytes(&map),
                }, &.{ rows, blocks, weights.len, 0 }, &work, &trap);
                try std.testing.expectEqualSlices(u32, &expected, &actual);
                // Only the second record handled by workgroup zero is live.
                var sparse: [persistent_union_groups+1][union_record_bytes/4]u32 = @splat(@splat(0xffffffff));
                sparse[persistent_union_groups] = map;
                @memset(&actual, 0);
                work = gpu.Work.init(&Memory.work);
                const reused = try matrixExpertUnionPersistent(storage, caps, format, down);
                _ = try gpu.interp.runKernel(&reused, caps, .{grid[0],persistent_union_groups,1}, &.{
                    &weights, std.mem.asBytes(&activations), std.mem.asBytes(&scales), std.mem.asBytes(&sums),
                    std.mem.asBytes(&Memory.table), std.mem.asBytes(&actual), std.mem.asBytes(&sparse),
                }, &.{rows,blocks,weights.len,0,sparse.len}, &work, &trap);
                try std.testing.expectEqualSlices(u32, &expected, &actual);
                var compact_map: [compact_union_groups + 1][union_record_bytes / 4]u32 = @splat(@splat(0xffffffff));
                compact_map[compact_union_groups] = map;
                var counts = [_]u32{grid[0], compact_map.len, 1};
                @memset(&actual, 0);
                work = gpu.Work.init(&Memory.work);
                const compact_kernel = try matrixExpertUnionCompact(storage, caps, format, down);
                _ = try gpu.interp.runKernel(&compact_kernel, caps, .{grid[0], compact_union_groups, 1}, &.{
                    &weights, std.mem.asBytes(&activations), std.mem.asBytes(&scales), std.mem.asBytes(&sums),
                    std.mem.asBytes(&Memory.table), std.mem.asBytes(&actual), std.mem.asBytes(&compact_map), std.mem.asBytes(&counts),
                }, &.{rows, blocks, weights.len, 0}, &work, &trap);
                try std.testing.expectEqualSlices(u32, &expected, &actual);
            }
        }
    }
}
