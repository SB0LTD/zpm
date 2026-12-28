//! Qwen3.5 gated attention and Gated DeltaNet on ZPM's GPU-neutral kernel IR.
//! The 16 query heads, four KV heads, 256-wide heads and partial 64-wide
//! NeoX rotary embedding match the supported Qwen3.5 GGUF plan.
const std = @import("std");
const gpu = @import("gpu");
const common = @import("lfm3_kir");
const kir = gpu.kir;
const Builder = common.Builder;
const R = common.R;
const U = common.U;
const F = common.F;
const NO = common.NO;
const V = kir.V;

pub const heads = 16;
pub const kv_heads = 4;
pub const head_dim = 256;
pub const rotary_dim = 64;

pub const AttentionParams = struct {
    context: u32,
    position: u32,
    epsilon: f32,

    pub fn words(params: AttentionParams) [3]u32 {
        return .{ params.context, params.position, @bitCast(params.epsilon) };
    }

    pub fn cacheBytes(params: AttentionParams) usize {
        return @as(usize, params.context) * kv_heads * head_dim * 2 * @sizeOf(f32);
    }
};

/// Bindings: interleaved query/gate, K, V, Q norm, K norm, the current
/// position's [32][cos,sin], prepared Q, and the layer's F32 KV cache.
pub fn prepareAttention(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return prepareAttentionTile(storage, caps, false, kv_heads, false, false);
}

pub fn prepareAttentionBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return prepareAttentionTile(storage, caps, true, kv_heads, false, false);
}

pub fn prepareAttentionGrouped(storage: kir.Storage, caps: gpu.Caps, comptime kv_count: u32) !kir.Kernel {
    return prepareAttentionTile(storage, caps, false, kv_count, false, false);
}

pub fn prepareAttentionKvGrouped(storage: kir.Storage, caps: gpu.Caps, comptime kv_count: u32) !kir.Kernel {
    return prepareAttentionTile(storage, caps, false, kv_count, true, false);
}

/// Prepare strided projections for known rows. Emit complete K/V rows
/// in token order for a subsequent row-wise quantization dispatch.
pub fn prepareAttentionRows(storage: kir.Storage, caps: gpu.Caps, comptime kv_count: u32, comptime kv_only: bool) !kir.Kernel {
    return prepareAttentionTile(storage, caps, true, kv_count, kv_only, true);
}

fn prepareAttentionTile(storage: kir.Storage, caps: gpu.Caps, comptime batch: bool, comptime kv_count: u32, comptime kv_only: bool, comptime row_major: bool) !kir.Kernel {
    const kv_shift = comptime std.math.log2_int(u32, kv_count * head_dim * 4);
    var k = common.begin(storage, "qwen35_attention_prepare", 64);
    var b = Builder.init(&k, caps);
    const QG = k.binding();
    const K = k.binding();
    const VB = k.binding();
    const QN = k.binding();
    const KN = k.binding();
    const ROPE = k.binding();
    const Q = k.binding();
    const KV = k.binding();
    k.param_words = 3;
    b.needExchange(64);
    const t = b.tid(0);
    const h = if (kv_only) b.add(R(b.gid(0)), U(heads)) else b.gid(0);
    const is_q = b.icmp(.u32, .lt, R(h), U(heads));
    const kh = b.sub(R(h), U(heads));
    const t4 = b.shl(R(t), 2);
    const token = if (batch) b.gid(1) else V.none;
    const projection_base = if (row_major) b.mul(R(token), R(b.param(0))) else V.none;
    const rope_base = if (row_major) b.mul(R(token), R(b.param(1))) else V.none;
    const qg_offset = if (row_major) b.add(R(b.shl(R(h), 11)), R(projection_base))
        else if (batch) b.add(R(b.shl(R(h), 11)), R(b.shl(R(token), 15))) else b.shl(R(h), 11);
    const qoff = b.add(R(qg_offset), R(t4));
    const kv_offset = if (row_major) b.add(R(b.shl(R(kh), 10)), R(projection_base))
        else if (batch) b.add(R(b.shl(R(kh), 10)), R(b.shl(R(token), kv_shift))) else b.shl(R(kh), 10);
    const koff = b.add(R(kv_offset), R(t4));
    var values: [4]V = undefined;
    var norms: [4]V = undefined;
    for (0..4) |j| {
        values[j] = b.mov(.f32, F(0));
        norms[j] = b.mov(.f32, F(0));
    }
    b.if_(is_q);
    for (0..4) |j| {
        const offset: u32 = @intCast(j * 256);
        b.set(values[j], .mov, .f32, R(b.ld(QG, .f32, R(qoff), offset, 5)), NO, NO);
        b.set(norms[j], .mov, .f32, R(b.ld(QN, .f32, R(t4), offset, 5)), NO, NO);
    }
    b.else_();
    for (0..4) |j| {
        const offset: u32 = @intCast(j * 256);
        b.set(values[j], .mov, .f32, R(b.ld(K, .f32, R(koff), offset, 5)), NO, NO);
        b.set(norms[j], .mov, .f32, R(b.ld(KN, .f32, R(t4), offset, 5)), NO, NO);
    }
    b.endif();
    const total = b.ddAdd(b.ddAdd(b.square(values[0]), b.square(values[1])), b.ddAdd(b.square(values[2]), b.square(values[3])));
    const inverse = b.normInverse(b.xorReduceDD(total, 64, t), F(256), R(b.as(.f32, b.param(2))));
    for (0..4) |j| values[j] = b.fmul(R(b.fmul(R(values[j]), R(inverse))), R(norms[j]));

    // The first 64 elements are rotated in pairs 32 apart; the other 192
    // keep their normalized values. Every thread participates in the exchange.
    const partner = b.xorPartner(values[0], 32, t);
    const pair = b.band(R(t), U(31));
    const rope_offset = if (row_major) b.add(R(b.shl(R(pair), 3)), R(rope_base))
        else if (batch) b.add(R(b.shl(R(pair), 3)), R(b.shl(R(token), 8))) else b.shl(R(pair), 3);
    const cs = b.ldv(ROPE, .f32, R(rope_offset), 0, 2);
    const own_cos = b.fmul(R(values[0]), R(common.at(cs, 0)));
    const other_sin = b.fmul(R(partner), R(common.at(cs, 1)));
    values[0] = b.sel(.f32, b.icmp(.u32, .lt, R(t), U(32)), R(b.fsub(R(own_cos), R(other_sin))), R(b.fadd(R(own_cos), R(other_sin))));

    b.if_(is_q);
    const qhead = if (batch) b.add(R(b.shl(R(h), 10)), R(b.shl(R(token), 14))) else b.shl(R(h), 10);
    const dst_q = b.add(R(qhead), R(t4));
    for (0..4) |j| b.st(Q, R(dst_q), @intCast(j * 256), 5, values[j]);
    b.else_();
    const row = if (row_major) b.add(R(b.shl(R(token), kv_shift + 1)), R(b.shl(R(kh), 10))) else offset: {
        const context = b.param(0);
        const position = if (batch) b.add(R(b.param(1)), R(token)) else b.param(1);
        break :offset b.shl(R(b.add(R(b.mul(R(kh), R(context))), R(position))), 10);
    };
    const dst_k = b.add(R(row), R(t4));
    const dst_v = if (row_major) b.add(R(dst_k), U(kv_count * head_dim * 4))
        else b.add(R(dst_k), R(b.shl(R(b.param(0)), kv_shift)));
    for (0..4) |j| {
        const offset: u32 = @intCast(j * 256);
        b.st(KV, R(dst_k), offset, 5, values[j]);
        b.st(KV, R(dst_v), offset, 5, b.ld(VB, .f32, R(koff), offset, 5));
    }
    b.endif();
    try k.finish();
    return k;
}

test "split packed recurrence writes the bits of the one-group kernel" {
    const tokens = 5;
    const value_heads = 18; // Value heads past 16 share a Q/K head.
    const qkv_words = gdn_packed_qkv_bytes / 4;
    const inner = gdn_value_heads * gdn_head_dim;
    const cells = gdn_head_dim * gdn_head_dim;
    const Memory = struct {
        var instructions: [8192]kir.Inst = undefined;
        var types: [8192]kir.Ty = undefined;
        var work: [16 << 20]u8 align(64) = undefined;
        var qkv: [tokens * qkv_words]f32 align(16) = undefined;
        var coeff: [tokens * 2 * gdn_value_heads]f32 align(16) = undefined;
        var a: [gdn_value_heads]f32 align(16) = undefined;
        var bias: [gdn_value_heads]f32 align(16) = undefined;
        var norm: [gdn_head_dim]f32 align(16) = undefined;
        var state: [2][value_heads * cells]f32 align(16) = undefined;
        var out: [2][tokens * inner]f32 align(16) = @splat(@splat(0));
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var prng = std.Random.DefaultPrng.init(0x9d17);
    const random = prng.random();
    inline for (.{ &Memory.qkv, &Memory.coeff, &Memory.bias, &Memory.norm, &Memory.state[0] }) |values| {
        for (values) |*x| x.* = random.float(f32) * 2 - 1;
    }
    for (&Memory.a) |*x| x.* = -random.float(f32);
    Memory.state[1] = Memory.state[0];
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    caps.shared_bytes = 96 << 10; // the one-group kernel keeps a whole head
    var trap: gpu.interp.Trap = .{};
    const bytes = std.mem.sliceAsBytes;
    const gate = bytes(Memory.qkv[gdn_qkv_width..]);
    const alpha = bytes(Memory.coeff[gdn_value_heads..]);
    const epsilon: u32 = @bitCast(@as(f32, 1.0e-6));
    const params = [_]u32{ epsilon, tokens, 2 * gdn_value_heads * 4 };
    for (0..2) |which| {
        const bindings = [_][]u8{ bytes(&Memory.qkv), gate, alpha, bytes(&Memory.coeff), bytes(&Memory.a), bytes(&Memory.bias), bytes(&Memory.norm), bytes(&Memory.state[which]), bytes(&Memory.out[which]) };
        var work = gpu.Work.init(&Memory.work);
        if (which == 0) {
            const kernel = try gdnSigmoidBatch(storage, caps);
            _ = try gpu.interp.runKernel(&kernel, caps, .{ value_heads, 1, 1 }, &bindings, &params, &work, &trap);
        } else {
            const prepare = try gdnPreparePacked(storage, caps);
            _ = try gpu.interp.runKernel(&prepare, caps, .{ gdn_qk_heads, tokens, 1 }, &.{bytes(&Memory.qkv)}, &.{}, &work, &trap);
            work = gpu.Work.init(&Memory.work);
            const columns = try gdnColumnsPacked(storage, caps);
            _ = try gpu.interp.runKernel(&columns, caps, .{ value_heads, gdn_head_dim / gdn_column_threads, 1 }, &bindings, &params, &work, &trap);
            work = gpu.Work.init(&Memory.work);
            const normalize = try gdnNormalizePacked(storage, caps);
            _ = try gpu.interp.runKernel(&normalize, caps, .{ value_heads, tokens, 1 }, &.{ bytes(&Memory.out[1]), gate, bytes(&Memory.norm) }, &.{epsilon}, &work, &trap);
        }
    }
    try std.testing.expectEqualSlices(u32, @ptrCast(&Memory.state[0]), @ptrCast(&Memory.state[1]));
    try std.testing.expectEqualSlices(u32, @ptrCast(&Memory.out[0]), @ptrCast(&Memory.out[1]));
    try std.testing.expect(Memory.out[0][1] != 0);
}

test "strided known-row attention preserves scalar Q and KV bits" {
    const kv_count = 2;
    const rows = 2;
    const query_width = heads * head_dim;
    const kv_width = kv_count * head_dim;
    const stride = 2 * query_width + 2 * kv_width + 4;
    const rope_stride = rotary_dim + 4;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{.insts = &Memory.instructions, .tys = &Memory.types};
    const caps = gpu.interp_caps;
    var input: [rows][stride]f32 align(16) = undefined;
    for (&input, 0..) |*row, token| for (row, 0..) |*value, i| {
        value.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 13 + token * 7) % 29)) - 14)) / 32;
    };
    var rope: [rows][rope_stride]f32 align(16) = undefined;
    for (&rope, 0..) |*row, token| for (row, 0..) |*value, i| {
        value.* = @as(f32, @floatFromInt((i * 5 + token * 3) % 17)) / 16;
    };
    var norm: [head_dim]f32 align(16) = @splat(0.75);
    var expected_q: [rows][query_width]u32 align(16) = undefined;
    var expected_kv: [rows][2 * kv_width]u32 align(16) = undefined;
    var actual_q: [rows][query_width]u32 align(16) = undefined;
    var actual_kv: [rows][2 * kv_width]u32 align(16) = undefined;
    const epsilon: u32 = @bitCast(@as(f32, 1e-6));
    var trap: gpu.interp.Trap = .{};
    inline for (.{ false, true }) |kv_only| {
        const row_kernel = try prepareAttentionTile(storage, caps, false, kv_count, kv_only, false);
        const groups = if (kv_only) kv_count else heads + kv_count;
        for (0..rows) |i| {
            var work = gpu.Work.init(&Memory.work);
            _ = try gpu.interp.runKernel(&row_kernel, caps, .{groups, 1, 1}, &.{
                std.mem.asBytes(&input[i]), std.mem.sliceAsBytes(input[i][2 * query_width ..]),
                std.mem.sliceAsBytes(input[i][2 * query_width + kv_width ..]), std.mem.asBytes(&norm),
                std.mem.asBytes(&norm), std.mem.asBytes(&rope[i]),
                std.mem.asBytes(&expected_q[i]), std.mem.asBytes(&expected_kv[i]),
            }, &.{1, 0, epsilon}, &work, &trap);
        }
        const bulk_kernel = try prepareAttentionRows(storage, caps, kv_count, kv_only);
        var work = gpu.Work.init(&Memory.work);
        const projections = std.mem.asBytes(&input);
        _ = try gpu.interp.runKernel(&bulk_kernel, caps, .{groups, rows, 1}, &.{
            projections, projections[2 * query_width * 4 ..], projections[(2 * query_width + kv_width) * 4 ..],
            std.mem.asBytes(&norm), std.mem.asBytes(&norm), std.mem.asBytes(&rope),
            std.mem.asBytes(&actual_q), std.mem.asBytes(&actual_kv),
        }, &.{stride * 4, rope_stride * 4, epsilon}, &work, &trap);
        if (!kv_only) try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected_q), std.mem.asBytes(&actual_q));
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected_kv), std.mem.asBytes(&actual_kv));
    }
}

/// One warp per (query head, visible position). Bindings: Q, KV, scores.
/// The score stride is the cache context capacity.
pub fn attentionScores(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionScoresTile(storage, caps, false, kv_heads);
}

pub fn attentionScoresBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionScoresTile(storage, caps, true, kv_heads);
}

pub fn attentionScoresGrouped(storage: kir.Storage, caps: gpu.Caps, comptime kv_count: u32) !kir.Kernel {
    return attentionScoresTile(storage, caps, false, kv_count);
}

fn attentionScoresTile(storage: kir.Storage, caps: gpu.Caps, comptime batch: bool, comptime kv_count: u32) !kir.Kernel {
    var k = common.begin(storage, "qwen35_attention_scores", 32);
    var b = Builder.init(&k, caps);
    const Q = k.binding();
    const KV = k.binding();
    const S = k.binding();
    k.param_words = 3;
    b.needExchange(32);
    const t = b.tid(0);
    const pos = b.gid(0);
    const h = b.gid(1);
    const context = b.param(0);
    const kh = b.shr(R(h), comptime std.math.log2_int(u32, heads / kv_count));
    const t4 = b.shl(R(t), 2);
    const token = if (batch) b.gid(2) else V.none;
    if (batch) b.if_(b.icmp(.u32, .le, R(pos), R(b.add(R(b.param(1)), R(token)))));
    const qhead = if (batch) b.add(R(b.shl(R(h), 10)), R(b.shl(R(token), 14))) else b.shl(R(h), 10);
    const qoff = b.add(R(qhead), R(t4));
    const krow = b.add(R(b.mul(R(kh), R(context))), R(pos));
    const koff = b.add(R(b.shl(R(krow), 10)), R(t4));
    var dot = b.mov(.f32, F(0));
    for (0..8) |j| {
        const offset: u32 = @intCast(j * 128);
        const q = b.ld(Q, .f32, R(qoff), offset, 5);
        const key = b.ld(KV, .f32, R(koff), offset, 5);
        dot = b.fadd(R(dot), R(b.fmul(R(q), R(key))));
    }
    const score = b.fmul(R(b.xorReduce(.fadd, .f32, dot, 32, t)), F(0.0625));
    b.if_(b.icmp(.u32, .eq, R(t), U(0)));
    const head = if (batch) b.add(R(h), R(b.shl(R(token), 4))) else h;
    const off = b.shl(R(b.add(R(b.mul(R(head), R(context))), R(pos))), 2);
    b.st(S, R(off), 0, 5, score);
    b.endif();
    if (batch) b.endif();
    try k.finish();
    return k;
}

/// In-place F32 softmax for each query head; only positions 0..position
/// participate. The shared reduction is uniform even on a partial tile.
pub fn attentionSoftmax(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionSoftmaxTile(storage, caps, false);
}

pub fn attentionSoftmaxBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionSoftmaxTile(storage, caps, true);
}

fn attentionSoftmaxTile(storage: kir.Storage, caps: gpu.Caps, comptime batch: bool) !kir.Kernel {
    var k = common.begin(storage, "qwen35_attention_softmax", 64);
    var b = Builder.init(&k, caps);
    const S = k.binding();
    k.param_words = 3;
    b.needExchange(64);
    const t = b.tid(0);
    const h = b.gid(0);
    const context = b.param(0);
    const token = if (batch) b.gid(1) else V.none;
    const position = if (batch) b.add(R(b.param(1)), R(token)) else b.param(1);
    const count = b.add(R(position), U(1));
    const passes = b.shr(R(b.add(R(count), U(63))), 6);
    const head = if (batch) b.add(R(h), R(b.shl(R(token), 4))) else h;
    const base = b.shl(R(b.mul(R(head), R(context))), 2);
    const c = b.mov(.u32, U(0));
    const maximum = b.mov(.f32, F(-std.math.inf(f32)));
    b.loop();
    {
        const e = b.add(R(b.shl(R(c), 6)), R(t));
        const ok = b.icmp(.u32, .lt, R(e), R(count));
        const off = b.add(R(base), R(b.shl(R(b.umin(R(e), R(position))), 2)));
        const v = b.ld(S, .f32, R(off), 0, 5);
        b.set(maximum, .sel, .f32, R(b.fmax(R(maximum), R(v))), R(maximum), R(ok));
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(passes)));
    }
    b.endloop();
    const top = b.xorReduce(.fmax, .f32, maximum, 64, t);
    const sum = b.mov(.f32, F(0));
    b.set(c, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const e = b.add(R(b.shl(R(c), 6)), R(t));
        const ok = b.icmp(.u32, .lt, R(e), R(count));
        const off = b.add(R(base), R(b.shl(R(b.umin(R(e), R(position))), 2)));
        const v = b.expCpu(b.fsub(R(b.ld(S, .f32, R(off), 0, 5)), R(top)));
        b.if_(ok);
        b.st(S, R(off), 0, 5, v);
        b.set(sum, .fadd, .f32, R(sum), R(v), NO);
        b.endif();
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(passes)));
    }
    b.endloop();
    const inverse = b.fdiv(F(1), R(b.xorReduce(.fadd, .f32, sum, 64, t)));
    b.set(c, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const e = b.add(R(b.shl(R(c), 6)), R(t));
        const ok = b.icmp(.u32, .lt, R(e), R(count));
        const off = b.add(R(base), R(b.shl(R(b.umin(R(e), R(position))), 2)));
        const v = b.fmul(R(b.ld(S, .f32, R(off), 0, 5)), R(inverse));
        b.if_(ok);
        b.st(S, R(off), 0, 5, v);
        b.endif();
        b.set(c, .iadd, .u32, R(c), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(c), R(passes)));
    }
    b.endloop();
    try k.finish();
    return k;
}

/// Bindings: KV, normalized scores, interleaved query/gate, gated values.
pub fn attentionValues(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionValuesTile(storage, caps, false, kv_heads);
}

pub fn attentionValuesBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionValuesTile(storage, caps, true, kv_heads);
}

pub fn attentionValuesGrouped(storage: kir.Storage, caps: gpu.Caps, comptime kv_count: u32) !kir.Kernel {
    return attentionValuesTile(storage, caps, false, kv_count);
}

fn attentionValuesTile(storage: kir.Storage, caps: gpu.Caps, comptime batch: bool, comptime kv_count: u32) !kir.Kernel {
    var k = common.begin(storage, "qwen35_attention_values", 64);
    var b = Builder.init(&k, caps);
    const KV = k.binding();
    const S = k.binding();
    const QG = k.binding();
    const OUT = k.binding();
    k.param_words = 3;
    const t = b.tid(0);
    const h = b.gid(0);
    const context = b.param(0);
    const token = if (batch) b.gid(1) else V.none;
    const position = if (batch) b.add(R(b.param(1)), R(token)) else b.param(1);
    const kh = b.shr(R(h), comptime std.math.log2_int(u32, heads / kv_count));
    const t4 = b.shl(R(t), 2);
    const vhead = b.mul(R(b.add(R(kh), U(kv_count))), R(context));
    const head = if (batch) b.add(R(h), R(b.shl(R(token), 4))) else h;
    const score_base = b.shl(R(b.mul(R(head), R(context))), 2);
    const pos = b.mov(.u32, U(0));
    var values: [4]V = undefined;
    for (&values) |*v| v.* = b.mov(.f32, F(0));
    b.loop();
    {
        const off = b.add(R(b.shl(R(b.add(R(vhead), R(pos))), 10)), R(t4));
        const weight = b.ld(S, .f32, R(b.add(R(score_base), R(b.shl(R(pos), 2)))), 0, 5);
        for (0..4) |j| {
            const v = b.ld(KV, .f32, R(off), @intCast(j * 256), 5);
            b.set(values[j], .fadd, .f32, R(values[j]), R(b.fmul(R(weight), R(v))), NO);
        }
        b.set(pos, .iadd, .u32, R(pos), U(1), NO);
        b.brk(b.icmp(.u32, .gt, R(pos), R(position)));
    }
    b.endloop();
    const gate_head = if (batch) b.add(R(b.shl(R(h), 11)), R(b.shl(R(token), 15))) else b.shl(R(h), 11);
    const gate = b.add(R(gate_head), R(t4));
    const out_head = if (batch) b.add(R(b.shl(R(h), 10)), R(b.shl(R(token), 14))) else b.shl(R(h), 10);
    const output = b.add(R(out_head), R(t4));
    for (0..4) |j| {
        const offset: u32 = @intCast(j * 256);
        const g = b.ld(QG, .f32, R(gate), 1024 + offset, 5);
        b.st(OUT, R(output), offset, 5, b.fmul(R(values[j]), R(b.sigmoid(g))));
    }
    try k.finish();
    return k;
}

pub const gdn_qk_heads = 16;
pub const gdn_value_heads = 32;
pub const gdn_head_dim = 128;
pub const gdn_qkv_width = 8192;
pub const gdn_value_width = 4096;
pub const conv_taps = 4;

/// Bindings: QKV projection (updated in place), four-tap channel-major
/// filter, four-tap channel-major convolution state.
pub fn gdnConvolution(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnConvolutionImpl(storage, caps, false);
}

pub fn gdnConvolutionTo(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnConvolutionImpl(storage, caps, true);
}

fn gdnConvolutionImpl(storage: kir.Storage, caps: gpu.Caps, comptime separate_write: bool) !kir.Kernel {
    var k = common.begin(storage, if (separate_write) "qwen35_gdn_conv_to" else "qwen35_gdn_conv", 128);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    const W = k.binding();
    const STATE = k.binding();
    const NEXT = if (separate_write) k.binding() else STATE;
    const channel = b.add(R(b.shl(R(b.gid(0)), 7)), R(b.tid(0)));
    const xoff = b.shl(R(channel), 2);
    const off = b.shl(R(channel), 4);
    const v = [_]V{
        b.ld(STATE, .f32, R(off), 4, 5),
        b.ld(STATE, .f32, R(off), 8, 5),
        b.ld(STATE, .f32, R(off), 12, 5),
        b.ld(QKV, .f32, R(xoff), 0, 5),
    };
    var sum = b.fmul(R(v[0]), R(b.ld(W, .f32, R(off), 0, 5)));
    for (1..4) |j| {
        const offset: u32 = @intCast(j * 4);
        sum = b.fadd(R(sum), R(b.fmul(R(v[j]), R(b.ld(W, .f32, R(off), offset, 5)))));
    }
    for (v, 0..) |value, j| b.st(NEXT, R(off), @intCast(j * 4), 5, value);
    b.st(QKV, R(xoff), 0, 5, b.silu(sum));
    try k.finish();
    return k;
}

/// Convolve a tile in causal order, keeping the three prior values per
/// channel in registers during the whole tile.
pub fn gdnConvolutionBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnConvolutionBatchCore(storage, caps, false, false);
}

pub fn gdnConvolutionCheckpoint(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnConvolutionBatchCore(storage, caps, true, false);
}

test "a recurrence tile writes the bits of its tokens taken one at a time" {
    const heads_tested = 2;
    const qkv_words = gdn_packed_qkv_bytes / 4;
    const cells = gdn_head_dim * gdn_head_dim;
    const Memory = struct {
        var instructions: [16384]kir.Inst = undefined;
        var types: [16384]kir.Ty = undefined;
        var work: [24 << 20]u8 align(64) = undefined;
        var code: [512 << 10]u8 align(16) = undefined;
        var qkv: [3 * qkv_words]f32 align(16) = undefined;
        var coeff: [3 * 2 * gdn_value_heads]f32 align(16) = undefined;
        var a: [gdn_value_heads]f32 align(16) = undefined;
        var bias: [gdn_value_heads]f32 align(16) = undefined;
        var norm: [gdn_head_dim]f32 align(16) = undefined;
        var start: [heads_tested * cells]f32 align(16) = undefined;
        var first: [heads_tested * cells]f32 align(16) = undefined;
        var states: [2][3][heads_tested * cells]f32 align(16) = undefined;
        var out: [2][3 * gdn_value_heads * gdn_head_dim]f32 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var prng = std.Random.DefaultPrng.init(0x6d17);
    const random = prng.random();
    inline for (.{ &Memory.qkv, &Memory.coeff, &Memory.bias, &Memory.norm, &Memory.start }) |values| {
        for (values) |*x| x.* = random.float(f32) * 2 - 1;
    }
    for (&Memory.a) |*x| x.* = -random.float(f32);
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    caps.shared_bytes = @max(caps.shared_bytes, 128 << 10);
    const bytes = std.mem.sliceAsBytes;
    inline for (.{ 2, 3 }) |tokens| {
        for (&Memory.states) |*states| {
            states[0] = Memory.start;
            for (states[1..]) |*state| @memset(state, 0);
        }
        for (0..2) |which| {
            @memset(&Memory.out[which], 0);
            var work = gpu.Work.init(&Memory.work);
            var trap: gpu.interp.Trap = .{};
            const epsilon: u32 = @bitCast(@as(f32, 1e-6));
            const live = &Memory.states[which];
            const gates = Memory.qkv[gdn_qkv_width..];
            if (which == 0) {
                const kernel = try gdnStepSigmoidTo(storage, caps);
                for (0..tokens) |token| {
                    const coefficients = Memory.coeff[token * 2 * gdn_value_heads ..];
                    _ = try gpu.interp.runKernel(&kernel, caps, .{ heads_tested, 1, 1 }, &.{
                        bytes(Memory.qkv[token * qkv_words ..]), bytes(gates[token * qkv_words ..]), bytes(coefficients[gdn_value_heads..]), bytes(coefficients),
                        bytes(&Memory.a), bytes(&Memory.bias), bytes(&Memory.norm), bytes(&live[token -| 1]), bytes(Memory.out[0][token * gdn_value_heads * gdn_head_dim ..]), bytes(&live[token]),
                    }, &.{epsilon}, &work, &trap);
                    if (token == 0) Memory.first = live[0];
                }
                live[0] = Memory.first;
            } else {
                const kernel = try gdnSigmoidTile(storage, caps, tokens);
                const shared = [_][]u8{
                    bytes(&Memory.qkv), bytes(gates), bytes(Memory.coeff[gdn_value_heads..]), bytes(&Memory.coeff), bytes(&Memory.a),
                    bytes(&Memory.bias), bytes(&Memory.norm), bytes(&live[0]), bytes(&Memory.out[1]), bytes(&live[1]),
                };
                const bindings = if (tokens == 3) shared ++ [_][]u8{bytes(&live[2])} else shared;
                _ = try gpu.interp.runKernel(&kernel, caps, .{ heads_tested, 1, 1 }, &bindings, &.{ epsilon, tokens, 2 * gdn_value_heads * 4 }, &work, &trap);
            }
        }
        const card = gpu.nvidia_device.rtx5070(8 << 30);
        const kernel = try gdnSigmoidTile(storage, card, tokens);
        var compiler = gpu.Work.init(&Memory.work);
        const binary = try gpu.compileFor(&.{.sm_120}, &kernel, card, &compiler, &Memory.code);
        try std.testing.expect(binary.regs <= 255);
        for (0..tokens) |i| try std.testing.expectEqualSlices(u32, @ptrCast(&Memory.states[0][i]), @ptrCast(&Memory.states[1][i]));
        try std.testing.expectEqualSlices(u32, @ptrCast(&Memory.out[0]), @ptrCast(&Memory.out[1]));
        try std.testing.expect(Memory.out[1][0] != 0);
    }
}

/// Qwen4 packs the gate after each QKV row. Preserve the checkpoint for
/// every candidate while reusing the convolution filter and history.
pub fn gdnConvolutionTile(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32) !kir.Kernel {
    if (tokens < 2 or tokens > 3) return error.Unsupported;
    var k = common.begin(storage, "qwen4_gdn_conv_tile", 128);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    const W = k.binding();
    var states: [tokens]u8 = undefined;
    for (&states) |*state| state.* = k.binding();
    const channel = b.add(R(b.shl(R(b.gid(0)), 7)), R(b.tid(0)));
    const xoff = b.shl(R(channel), 2);
    const off = b.shl(R(channel), 4);
    var history = [_]V{ b.ld(states[0], .f32, R(off), 4, 5), b.ld(states[0], .f32, R(off), 8, 5), b.ld(states[0], .f32, R(off), 12, 5) };
    var filter: [4]V = undefined;
    for (&filter, 0..) |*weight, tap| weight.* = b.ld(W, .f32, R(off), @intCast(tap * 4), 5);
    for (states, 0..) |state, token| {
        const at = b.add(R(xoff), U(@intCast(token * gdn_packed_qkv_bytes)));
        const value = b.ld(QKV, .f32, R(at), 0, 5);
        var sum = b.fmul(R(history[0]), R(filter[0]));
        sum = b.fadd(R(sum), R(b.fmul(R(history[1]), R(filter[1]))));
        sum = b.fadd(R(sum), R(b.fmul(R(history[2]), R(filter[2]))));
        sum = b.fadd(R(sum), R(b.fmul(R(value), R(filter[3]))));
        for (history, 0..) |cell, tap| b.st(state, R(off), @intCast(tap * 4), 5, cell);
        b.st(state, R(off), 12, 5, value);
        b.st(QKV, R(at), 0, 5, b.silu(sum));
        history = .{ history[1], history[2], value };
    }
    try k.finish();
    return k;
}

/// The Qwen4 QKV rows also contain the gate. Known tokens only need the
/// live history after the last row.
pub fn gdnConvolutionPackedBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnConvolutionBatchCore(storage, caps, false, true);
}

const gdn_packed_qkv_bytes = (gdn_qkv_width + gdn_value_heads * gdn_head_dim) * 4;
pub const gdn_conv_state_bytes = gdn_qkv_width * conv_taps * 4;
pub const gdn_recurrent_state_bytes = gdn_value_heads * gdn_head_dim * gdn_head_dim * 4;

fn gdnConvolutionBatchCore(storage: kir.Storage, caps: gpu.Caps, comptime checkpoint: bool, comptime packed_qkv: bool) !kir.Kernel {
    var k = common.begin(storage, if (checkpoint) "qwen35_gdn_conv_checkpoint" else "qwen35_gdn_conv_batch", 128);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    const W = k.binding();
    const STATE = k.binding();
    k.param_words = if (checkpoint) 2 else 1;
    const count = b.param(0);
    const channel = b.add(R(b.shl(R(b.gid(0)), 7)), R(b.tid(0)));
    const xoff = b.shl(R(channel), 2);
    const off = b.shl(R(channel), 4);
    const plane = if (checkpoint) b.param(1) else V.none;
    const live_off = if (checkpoint) b.add(R(off), R(b.mul(R(plane), U(gdn_conv_state_bytes)))) else off;
    const history = [_]V{
        b.mov(.f32, F(0)),
        b.ld(STATE, .f32, R(live_off), 4, 5),
        b.ld(STATE, .f32, R(live_off), 8, 5),
        b.ld(STATE, .f32, R(live_off), 12, 5),
    };
    var filter: [4]V = undefined;
    for (&filter, 0..) |*weight, tap| weight.* = b.ld(W, .f32, R(off), @intCast(tap * 4), 5);
    const token = b.mov(.u32, U(0));
    b.loop();
    const token_offset = if (packed_qkv) b.mul(R(token), U(gdn_packed_qkv_bytes)) else b.shl(R(token), 15);
    const at = b.add(R(xoff), R(token_offset));
    const value = b.ld(QKV, .f32, R(at), 0, 5);
    var sum = b.fmul(R(history[1]), R(filter[0]));
    sum = b.fadd(R(sum), R(b.fmul(R(history[2]), R(filter[1]))));
    sum = b.fadd(R(sum), R(b.fmul(R(history[3]), R(filter[2]))));
    sum = b.fadd(R(sum), R(b.fmul(R(value), R(filter[3]))));
    b.st(QKV, R(at), 0, 5, b.silu(sum));
    for (0..3) |tap| b.set(history[tap], .mov, .f32, R(history[tap + 1]), NO, NO);
    b.set(history[3], .mov, .f32, R(value), NO, NO);
    if (checkpoint) {
        b.if_(b.icmp(.u32, .eq, R(token), U(0)));
        const checkpoint_off = b.add(R(off), R(b.mul(R(b.sub(U(1), R(plane))), U(gdn_conv_state_bytes))));
        for (history, 0..) |value_at_tap, tap| b.st(STATE, R(checkpoint_off), @intCast(tap * 4), 5, value_at_tap);
        b.endif();
    }
    b.set(token, .iadd, .u32, R(token), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(token), R(count)));
    b.endloop();
    for (history, 0..) |value_at_tap, tap| b.st(STATE, R(live_off), @intCast(tap * 4), 5, value_at_tap);
    try k.finish();
    return k;
}

pub const gdn_batch_shared_bytes = (gdn_head_dim * gdn_head_dim + 3 * gdn_head_dim) * 4;

/// One workgroup per value head, one thread per output column. Bindings:
/// convolved QKV, Z, alpha, beta, decay coefficient, dt bias, norm,
/// recurrent F32 state, and mixer output. Parameter zero is RMS epsilon.
/// Q/K heads use plain repeated tiling (head modulo 16).
pub fn gdnStep(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnRecurrent(storage, caps, false, false, false, gdn_head_dim, false, false, 0, false);
}

pub fn gdnStepSigmoid(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnRecurrent(storage, caps, false, false, false, gdn_head_dim, true, false, 0, false);
}

/// Read a committed state and write the tentative update to a separate plane.
pub fn gdnStepSigmoidTo(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnRecurrent(storage, caps, false, false, false, gdn_head_dim, true, true, 0, false);
}

/// Retain each head's recurrent matrix in shared memory and save the state
/// after each Qwen4 speculative row. The target can commit any prefix.
pub fn gdnSigmoidTile(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32) !kir.Kernel {
    if (caps.shared_bytes < gdn_batch_shared_bytes or tokens < 2 or tokens > 3) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, false, false, gdn_head_dim, true, false, tokens, true);
}

/// Retain a head in shared memory while advancing the tile in token order.
/// Parameters are RMS epsilon, token count, and coefficient stride in bytes.
pub fn gdnSigmoidBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < gdn_batch_shared_bytes) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, false, false, gdn_head_dim, true, false, 0, true);
}

pub fn gdnBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < gdn_batch_shared_bytes) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, false, false, gdn_head_dim, false, false, 0, false);
}

pub fn gdnBatchPrepared(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < gdn_batch_shared_bytes) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, true, false, gdn_head_dim, false, false, 0, false);
}

pub const gdn_split_columns = 64;
pub const gdn_vector_columns = 32;
pub const gdn_column_threads = 32;

/// Separate value columns share the same prepared query and key. Each group
/// advances disjoint state columns, then the output kernel normalizes the head.
pub fn gdnBatchSplit(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < (gdn_split_columns + 2) * gdn_head_dim * 4) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, true, false, gdn_split_columns, false, false, 0, false);
}

/// One warp advances 32 columns. Four consecutive state rows for each
/// column share a 16-byte shared-memory slot.
pub fn gdnBatchVector(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < (gdn_vector_columns + 2) * gdn_head_dim * 4) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, true, false, gdn_vector_columns, false, false, 0, false);
}

/// The recurrence over rows that carry Q, K, V and the gate together. Each
/// thread owns one state column and keeps its 128 cells in registers for the
/// whole chunk, so a token costs only uniform key and query loads. With
/// `gdnPreparePacked` before it and `gdnNormalizePacked` after it, the three
/// passes write the bits `gdnSigmoidBatch` writes. Bindings and parameters
/// are `gdnSigmoidBatch`'s. Grid: value heads, column groups.
pub fn gdnColumnsPacked(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    const groups_of_four = gdn_head_dim / 4;
    // Eight vectors are one 128-byte line: the first pass over a token's
    // keys, and the only pass over its queries, look a whole line ahead.
    const cold = 8;
    const warm = 3;
    var k = common.begin(storage, "qwen35_gdn_columns", gdn_column_threads);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    _ = k.binding(); // the gate, read by the output pass
    const ALPHA = k.binding();
    const BETA = k.binding();
    const A = k.binding();
    const BIAS = k.binding();
    _ = k.binding(); // the norm, read by the output pass
    const STATE = k.binding();
    const OUT = k.binding();
    k.param_words = 3;
    const h = b.gid(0);
    const column = b.add(R(b.tid(0)), R(b.mul(R(b.gid(1)), U(gdn_column_threads))));
    const column4 = b.shl(R(column), 2);
    const state_base = b.add(R(b.shl(R(h), 16)), R(column4));
    var cells: [gdn_head_dim]V = undefined;
    for (&cells, 0..) |*cell, row| {
        cell.* = b.reg(.f32);
        b.set(cell.*, .mov, .f32, R(b.ld(STATE, .f32, R(state_base), @intCast(row * gdn_head_dim * 4), 5)), NO, NO);
    }
    const h4 = b.shl(R(h), 2);
    const query_head = b.shl(R(b.band(R(h), U(gdn_qk_heads - 1))), 9);
    const value_head = b.add(R(b.shl(R(h), 9)), R(column4));
    const decay = b.ld(A, .f32, R(h4), 0, 5);
    const bias = b.ld(BIAS, .f32, R(h4), 0, 5);
    const token = b.mov(.u32, U(0));
    // A token's scalars are read during the token before it, so its first
    // operation never waits for memory.
    const Scalars = struct {
        fn load(q: *Builder, qkv: u8, alpha: u8, beta: u8, at: V, head4: V, value: V, stride: V) [3]V {
            const scalar_at = q.add(R(head4), R(q.mul(R(at), R(stride))));
            const value_at = q.add(R(q.mul(R(at), U(gdn_packed_qkv_bytes))), R(value));
            return .{ q.ld(alpha, .f32, R(scalar_at), 0, 5), q.ld(beta, .f32, R(scalar_at), 0, 5), q.ld(qkv, .f32, R(value_at), 4096 * 4, 5) };
        }
    };
    var scalars: [3]V = undefined;
    for (&scalars, Scalars.load(&b, QKV, ALPHA, BETA, token, h4, value_head, b.param(2))) |*scalar, value| {
        scalar.* = b.reg(.f32);
        b.set(scalar.*, .mov, .f32, R(value), NO, NO);
    }
    b.loop();
    const query_at = b.add(R(b.mul(R(token), U(gdn_packed_qkv_bytes))), R(query_head));
    const next_token = b.umin(R(b.add(R(token), U(1))), R(b.sub(R(b.param(1)), U(1))));
    const next = Scalars.load(&b, QKV, ALPHA, BETA, next_token, h4, value_head, b.param(2));
    var keys: [groups_of_four]V = undefined;
    var queries: [groups_of_four]V = undefined;
    for (keys[0..cold], 0..) |*key, i| key.* = b.ldv(QKV, .f32, R(query_at), @intCast(2048 * 4 + i * 16), 4);
    const alpha = b.fadd(R(scalars[0]), R(bias));
    const exponential = b.expCpu(alpha);
    const logarithm = b.op1(.flog2, .f32, R(b.fadd(F(1), R(exponential))));
    const normal = b.fmul(R(logarithm), F(0.6931471805599453));
    const softplus = b.sel(.f32, b.fcmp(.gt, R(alpha), F(20)), R(alpha), R(b.sel(.f32, b.fcmp(.lt, R(alpha), F(-20)), R(exponential), R(normal))));
    const g = b.expCpu(b.fmul(R(decay), R(softplus)));
    const beta = b.sigmoid(scalars[1]);
    var retrieved = b.mov(.f32, F(0));
    for (0..groups_of_four) |i| {
        if (i + cold < groups_of_four) {
            keys[i + cold] = b.ldv(QKV, .f32, R(query_at), @intCast(2048 * 4 + (i + cold) * 16), 4);
        } else {
            const first = i + cold - groups_of_four;
            queries[first] = b.ldv(QKV, .f32, R(query_at), @intCast(first * 16), 4);
        }
        for (0..4) |j| {
            const decayed = b.fmul(R(cells[i * 4 + j]), R(g));
            retrieved = b.fadd(R(retrieved), R(b.fmul(R(common.at(keys[i], j)), R(decayed))));
        }
    }
    const delta = b.fmul(R(b.fsub(R(scalars[2]), R(retrieved))), R(beta));
    for (keys[0..warm], 0..) |*key, i| key.* = b.ldv(QKV, .f32, R(query_at), @intCast(2048 * 4 + i * 16), 4);
    var mixed = b.mov(.f32, F(0));
    for (0..groups_of_four) |i| {
        if (i + warm < groups_of_four) keys[i + warm] = b.ldv(QKV, .f32, R(query_at), @intCast(2048 * 4 + (i + warm) * 16), 4);
        if (i + cold < groups_of_four) queries[i + cold] = b.ldv(QKV, .f32, R(query_at), @intCast((i + cold) * 16), 4);
        for (0..4) |j| {
            const cell = cells[i * 4 + j];
            // One write a token: a second would cost the allocator a second
            // register for every cell.
            const decayed = b.fmul(R(cell), R(g));
            b.set(cell, .fadd, .f32, R(decayed), R(b.fmul(R(common.at(keys[i], j)), R(delta))), NO);
            mixed = b.fadd(R(mixed), R(b.fmul(R(common.at(queries[i], j)), R(cell))));
        }
    }
    for (scalars, next) |scalar, value| b.set(scalar, .mov, .f32, R(value), NO, NO);
    b.st(OUT, R(b.add(R(b.shl(R(token), 14)), R(value_head))), 0, 5, mixed);
    b.set(token, .iadd, .u32, R(token), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(token), R(b.param(1))));
    b.endloop();
    for (cells, 0..) |cell, row| b.st(STATE, R(state_base), @intCast(row * gdn_head_dim * 4), 5, cell);
    try k.finish();
    return k;
}

/// Tokens whose keys and queries `gdnColumnsStaged` keeps in shared memory.
pub const gdn_stage_tokens = 16;
pub const gdn_stage_shared_bytes = (gdn_stage_tokens + 1) * gdn_head_dim * 8;

/// `gdnColumnsPacked` without its memory waits. A whole head is one group:
/// its threads read a window of keys and queries together, once, and then
/// advance from shared memory. One pass over the state applies a token's
/// update, forms its output and retrieves the next token's values. Sums are
/// fused and in four parts, so results agree to rounding, not in every bit.
/// Bindings and parameters are `gdnColumnsPacked`'s. Grid: value heads.
pub fn gdnColumnsStaged(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < gdn_stage_shared_bytes) return error.Unsupported;
    const groups_of_four = gdn_head_dim / 4;
    const ahead = 3;
    var k = common.begin(storage, "qwen35_gdn_columns_staged", gdn_head_dim);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    _ = k.binding(); // the gate, read by the output pass
    const ALPHA = k.binding();
    const BETA = k.binding();
    const A = k.binding();
    const BIAS = k.binding();
    _ = k.binding(); // the norm, read by the output pass
    const STATE = k.binding();
    const OUT = k.binding();
    k.param_words = 3;
    k.shared_bytes = gdn_stage_shared_bytes;
    const h = b.gid(0);
    const column = b.tid(0);
    const column4 = b.shl(R(column), 2);
    const state_base = b.add(R(b.shl(R(h), 16)), R(column4));
    var cells: [gdn_head_dim]V = undefined;
    for (&cells, 0..) |*cell, row| {
        cell.* = b.reg(.f32);
        b.set(cell.*, .mov, .f32, R(b.ld(STATE, .f32, R(state_base), @intCast(row * gdn_head_dim * 4), 5)), NO, NO);
    }
    const h4 = b.shl(R(h), 2);
    const query_head = b.shl(R(b.band(R(h), U(gdn_qk_heads - 1))), 9);
    const value_head = b.add(R(b.shl(R(h), 9)), R(column4));
    const decay = b.ld(A, .f32, R(h4), 0, 5);
    const bias = b.ld(BIAS, .f32, R(h4), 0, 5);
    const last = b.sub(R(b.param(1)), U(1));
    const Stage = struct {
        qkv: u8,
        head: V,
        last: V,
        lane: V,

        /// Slot s holds token first + s: 32 key vectors, then 32 query ones.
        fn fill(s: @This(), q: *Builder, first: V) void {
            const quarter = q.shr(R(s.lane), 5);
            const vector = q.shl(R(q.band(R(s.lane), U(31))), 4);
            const steps = gdn_stage_tokens / 4;
            var values: [2 * steps + 1]V = undefined;
            var slots: [steps + 1]V = undefined;
            for (&slots, 0..) |*slot, i| {
                slot.* = if (i == steps) q.mov(.u32, U(gdn_stage_tokens)) else q.add(R(quarter), U(@intCast(i * 4)));
                const token = q.umin(R(q.add(R(first), R(slot.*))), R(s.last));
                const at = q.add(R(q.add(R(q.mul(R(token), U(gdn_packed_qkv_bytes))), R(s.head))), R(vector));
                values[i * 2] = q.ldv(s.qkv, .f32, R(at), 2048 * 4, 4);
                if (i < steps) values[i * 2 + 1] = q.ldv(s.qkv, .f32, R(at), 0, 4);
            }
            // The loads are out before the wait for the window's last reader.
            q.barrier();
            for (slots, 0..) |slot, i| {
                const to = q.add(R(q.shl(R(slot), 10)), R(vector));
                // One warp writes the last slot, all four the others.
                if (i == steps) q.if_(q.icmp(.u32, .lt, R(s.lane), U(32)));
                q.sts(R(to), 0, values[i * 2], 4);
                if (i < steps) q.sts(R(to), 512, values[i * 2 + 1], 4) else q.endif();
            }
            q.barrier();
        }
    };
    const stage: Stage = .{ .qkv = QKV, .head = query_head, .last = last, .lane = column };
    const Scalars = struct {
        fn load(q: *Builder, qkv: u8, alpha: u8, beta: u8, at: V, head4: V, value: V, stride: V) [3]V {
            const scalar_at = q.add(R(head4), R(q.mul(R(at), R(stride))));
            const value_at = q.add(R(q.mul(R(at), U(gdn_packed_qkv_bytes))), R(value));
            return .{ q.ld(alpha, .f32, R(scalar_at), 0, 5), q.ld(beta, .f32, R(scalar_at), 0, 5), q.ld(qkv, .f32, R(value_at), 4096 * 4, 5) };
        }
    };
    const token = b.mov(.u32, U(0));
    var scalars: [3]V = undefined;
    for (&scalars, Scalars.load(&b, QKV, ALPHA, BETA, token, h4, value_head, b.param(2))) |*scalar, value| {
        scalar.* = b.reg(.f32);
        b.set(scalar.*, .mov, .f32, R(value), NO, NO);
    }
    stage.fill(&b, token);
    var parts: [4]V = undefined;
    for (&parts) |*part| part.* = b.mov(.f32, F(0));
    const start = b.mov(.u32, U(0));
    for (0..groups_of_four) |i| {
        const key = b.lds(.f32, R(start), @intCast(i * 16), 4);
        for (parts, 0..) |part, j| b.set(part, .ffma, .f32, R(common.at(key, j)), R(cells[i * 4 + j]), R(part));
    }
    const retrieved = b.fadd(R(b.fadd(R(parts[0]), R(parts[1]))), R(b.fadd(R(parts[2]), R(parts[3]))));
    b.loop();
    const slot = b.shl(R(b.band(R(token), U(gdn_stage_tokens - 1))), 10);
    const next_token = b.umin(R(b.add(R(token), U(1))), R(last));
    const next = Scalars.load(&b, QKV, ALPHA, BETA, next_token, h4, value_head, b.param(2));
    var keys: [groups_of_four]V = undefined;
    var queries: [groups_of_four]V = undefined;
    var following: [groups_of_four]V = undefined;
    const Rows = struct {
        fn load(q: *Builder, at: V, i: usize, own: []V, asked: []V, after: []V) void {
            own[i] = q.lds(.f32, R(at), @intCast(i * 16), 4);
            asked[i] = q.lds(.f32, R(at), @intCast(512 + i * 16), 4);
            after[i] = q.lds(.f32, R(at), @intCast(1024 + i * 16), 4);
        }
    };
    for (0..ahead) |i| Rows.load(&b, slot, i, &keys, &queries, &following);
    const alpha = b.fadd(R(scalars[0]), R(bias));
    const exponential = b.expCpu(alpha);
    const logarithm = b.op1(.flog2, .f32, R(b.fadd(F(1), R(exponential))));
    const normal = b.fmul(R(logarithm), F(0.6931471805599453));
    const softplus = b.sel(.f32, b.fcmp(.gt, R(alpha), F(20)), R(alpha), R(b.sel(.f32, b.fcmp(.lt, R(alpha), F(-20)), R(exponential), R(normal))));
    const g = b.expCpu(b.fmul(R(decay), R(softplus)));
    const beta = b.sigmoid(scalars[1]);
    const delta = b.fmul(R(b.fsub(R(scalars[2]), R(b.fmul(R(retrieved), R(g))))), R(beta));
    var mixed: [4]V = undefined;
    for (&mixed) |*part| part.* = b.mov(.f32, F(0));
    for (parts) |part| b.set(part, .mov, .f32, F(0), NO, NO);
    for (0..groups_of_four) |i| {
        if (i + ahead < groups_of_four) Rows.load(&b, slot, i + ahead, &keys, &queries, &following);
        var change: [4]V = undefined;
        for (&change, 0..) |*x, j| x.* = b.fmul(R(common.at(keys[i], j)), R(delta));
        // One write a token: a second would cost every cell a register.
        for (change, 0..) |x, j| b.set(cells[i * 4 + j], .ffma, .f32, R(cells[i * 4 + j]), R(g), R(x));
        for (mixed, 0..) |part, j| b.set(part, .ffma, .f32, R(common.at(queries[i], j)), R(cells[i * 4 + j]), R(part));
        for (parts, 0..) |part, j| b.set(part, .ffma, .f32, R(common.at(following[i], j)), R(cells[i * 4 + j]), R(part));
    }
    const output = b.fadd(R(b.fadd(R(mixed[0]), R(mixed[1]))), R(b.fadd(R(mixed[2]), R(mixed[3]))));
    b.st(OUT, R(b.add(R(b.shl(R(token), 14)), R(value_head))), 0, 5, output);
    b.set(retrieved, .mov, .f32, R(b.fadd(R(b.fadd(R(parts[0]), R(parts[1]))), R(b.fadd(R(parts[2]), R(parts[3]))))), NO, NO);
    for (scalars, next) |scalar, value| b.set(scalar, .mov, .f32, R(value), NO, NO);
    b.set(token, .iadd, .u32, R(token), U(1), NO);
    b.brk(b.icmp(.u32, .gt, R(token), R(last)));
    b.if_(b.icmp(.u32, .eq, R(b.band(R(token), U(gdn_stage_tokens - 1))), U(0)));
    stage.fill(&b, token);
    b.endif();
    b.endloop();
    for (cells, 0..) |cell, row| b.st(STATE, R(state_base), @intCast(row * gdn_head_dim * 4), 5, cell);
    try k.finish();
    return k;
}

test "staged recurrence agrees with the packed columns to rounding" {
    const tokens = 35; // two full windows and part of a third
    const heads_tested = 2;
    const qkv_words = gdn_packed_qkv_bytes / 4;
    const cells = gdn_head_dim * gdn_head_dim;
    const Memory = struct {
        var instructions: [8192]kir.Inst = undefined;
        var types: [8192]kir.Ty = undefined;
        var work: [16 << 20]u8 align(64) = undefined;
        var qkv: [tokens * qkv_words]f32 align(16) = undefined;
        var coeff: [tokens * 2 * gdn_value_heads]f32 align(16) = undefined;
        var a: [gdn_value_heads]f32 align(16) = undefined;
        var bias: [gdn_value_heads]f32 align(16) = undefined;
        var state: [2][heads_tested * cells]f32 align(16) = undefined;
        var out: [2][tokens * gdn_value_heads * gdn_head_dim]f32 align(16) = @splat(@splat(0));
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var prng = std.Random.DefaultPrng.init(0x57a6);
    const random = prng.random();
    // (keys and queries near unit length, as the first pass leaves them)
    for (&Memory.qkv) |*x| x.* = (random.float(f32) * 2 - 1) * 0.15;
    inline for (.{ &Memory.coeff, &Memory.bias, &Memory.state[0] }) |values| {
        for (values) |*x| x.* = random.float(f32) * 2 - 1;
    }
    for (&Memory.a) |*x| x.* = -random.float(f32);
    Memory.state[1] = Memory.state[0];
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    var trap: gpu.interp.Trap = .{};
    const bytes = std.mem.sliceAsBytes;
    for (0..2) |which| {
        const kernel = if (which == 0) try gdnColumnsPacked(storage, caps) else try gdnColumnsStaged(storage, caps);
        var work = gpu.Work.init(&Memory.work);
        _ = try gpu.interp.runKernel(&kernel, caps, .{ heads_tested, if (which == 0) gdn_head_dim / gdn_column_threads else 1, 1 }, &.{
            bytes(&Memory.qkv), bytes(&Memory.qkv), bytes(Memory.coeff[gdn_value_heads..]), bytes(&Memory.coeff), bytes(&Memory.a), bytes(&Memory.bias),
            bytes(&Memory.a), bytes(&Memory.state[which]), bytes(&Memory.out[which]),
        }, &.{ 0, tokens, 2 * gdn_value_heads * 4 }, &work, &trap);
    }
    inline for (.{ &Memory.state, &Memory.out }) |pair| {
        var energy: f64 = 0;
        var difference: f64 = 0;
        for (pair[0], pair[1]) |x, y| {
            energy += @as(f64, x) * x;
            difference += (@as(f64, x) - y) * (@as(f64, x) - y);
        }
        try std.testing.expect(energy > 1 and difference < energy * 1e-10);
    }
}

pub fn gdnNormalizeOutput(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnNormalizeCore(storage, caps, false);
}

/// The packed rows' output pass: a sigmoid gate read at the packed stride.
pub fn gdnNormalizePacked(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnNormalizeCore(storage, caps, true);
}

fn gdnNormalizeCore(storage: kir.Storage, caps: gpu.Caps, comptime packed_qkv: bool) !kir.Kernel {
    var k = common.begin(storage, "qwen35_gdn_norm_output", gdn_head_dim);
    var b = Builder.init(&k, caps);
    const MIXED = k.binding();
    const GATE = k.binding();
    const NORM = k.binding();
    k.param_words = 1;
    b.needExchange(gdn_head_dim);
    const lane = b.tid(0);
    const lane_bytes = b.shl(R(lane), 2);
    const at = b.add(R(lane_bytes), R(b.add(R(b.shl(R(b.gid(0)), 9)), R(b.shl(R(b.gid(1)), 14)))));
    const mixed = b.ld(MIXED, .f32, R(at), 0, 5);
    const gate_at = if (packed_qkv) b.add(R(lane_bytes), R(b.add(R(b.shl(R(b.gid(0)), 9)), R(b.mul(R(b.gid(1)), U(gdn_packed_qkv_bytes)))))) else at;
    const gate = b.ld(GATE, .f32, R(gate_at), 0, 5);
    const total = b.xorReduceDD(b.square(mixed), gdn_head_dim, lane);
    const inverse = b.normInverse(total, F(gdn_head_dim), R(b.as(.f32, b.param(0))));
    const weight = b.ld(NORM, .f32, R(lane_bytes), 0, 5);
    const value = b.fmul(R(b.fmul(R(b.fmul(R(mixed), R(inverse))), R(weight))), R(if (packed_qkv) b.sigmoid(gate) else b.silu(gate)));
    b.st(MIXED, R(at), 0, 5, value);
    try k.finish();
    return k;
}

/// Save state immediately after the first token of a two-token verification pass.
pub fn gdnBatchCheckpoint(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < gdn_batch_shared_bytes) return error.Unsupported;
    return gdnRecurrent(storage, caps, true, false, true, gdn_head_dim, false, false, 0, false);
}

/// Normalize each Q/K head once, across all positions in parallel. Two
/// value heads share each prepared Q/K pair.
pub fn gdnPrepareBatch(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnPrepareCore(storage, caps, false);
}

pub fn gdnPreparePacked(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gdnPrepareCore(storage, caps, true);
}

fn gdnPrepareCore(storage: kir.Storage, caps: gpu.Caps, comptime packed_qkv: bool) !kir.Kernel {
    var k = common.begin(storage, "qwen35_gdn_prepare_batch", gdn_head_dim);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    b.needExchange(gdn_head_dim);
    const lane = b.tid(0);
    const head = b.gid(0);
    const token = b.gid(1);
    const row = if (packed_qkv) b.mul(R(token), U(gdn_packed_qkv_bytes)) else b.shl(R(token), 15);
    const off = b.add(R(row), R(b.add(R(b.shl(R(head), 9)), R(b.shl(R(lane), 2)))));
    const q = b.ld(QKV, .f32, R(off), 0, 5);
    const key = b.ld(QKV, .f32, R(off), 2048 * 4, 5);
    const normalized = gdnNormalizeQk(&b, lane, q, key);
    b.st(QKV, R(off), 0, 5, normalized[0]);
    b.st(QKV, R(off), 2048 * 4, 5, normalized[1]);
    try k.finish();
    return k;
}

fn gdnNormalizeQk(b: *Builder, lane: V, q: V, key: V) [2]V {
    const q_sum = b.xorReduceDD(b.square(q), gdn_head_dim, lane);
    const k_sum = b.xorReduceDD(b.square(key), gdn_head_dim, lane);
    const q_inv = b.normInverse(q_sum, F(1), F(1.0e-6));
    const k_inv = b.normInverse(k_sum, F(1), F(1.0e-6));
    return .{ b.fmul(R(b.fmul(R(q), R(q_inv))), F(1.0 / @sqrt(@as(f32, gdn_head_dim)))), b.fmul(R(key), R(k_inv)) };
}

fn gdnRecurrent(storage: kir.Storage, caps: gpu.Caps, comptime batch: bool, comptime prepared: bool, comptime checkpoint: bool, comptime columns: u32, comptime sigmoid_output: bool, comptime separate_write: bool, comptime tile_tokens: u32, comptime packed_qkv: bool) !kir.Kernel {
    const split = columns != gdn_head_dim;
    const vector = columns == gdn_vector_columns;
    const state_shift = comptime std.math.log2_int(u32, columns * 4);
    var k = common.begin(storage, if (vector) "qwen35_gdn_vector" else if (split) "qwen35_gdn_split" else if (checkpoint) "qwen35_gdn_checkpoint" else if (batch) "qwen35_gdn_batch" else "qwen35_gdn_step", columns);
    var b = Builder.init(&k, caps);
    const QKV = k.binding();
    const Z = k.binding();
    const ALPHA = k.binding();
    const BETA = k.binding();
    const A = k.binding();
    const BIAS = k.binding();
    const NORM = k.binding();
    const STATE = k.binding();
    const OUT = k.binding();
    const NEXT = if (separate_write) k.binding() else STATE;
    var tile_states: [tile_tokens]u8 = undefined;
    if (tile_tokens != 0) {
        tile_states[0] = STATE;
        for (tile_states[1..]) |*state| state.* = k.binding();
    }
    k.param_words = if (checkpoint) 4 else if (batch) 3 else 1;
    if (!split) b.needExchange(gdn_head_dim);
    const q_shared = k.shared_bytes;
    const k_shared = q_shared + gdn_head_dim * 4;
    k.shared_bytes += 2 * gdn_head_dim * 4;
    const lane = b.tid(0);
    const local_bytes = b.shl(R(lane), 2);
    const state_column = if (vector) b.shl(R(lane), 4) else local_bytes;
    const dv = if (split) b.add(R(lane), R(b.mul(R(b.gid(1)), U(columns)))) else lane;
    const h = b.gid(0);
    const qh = b.band(R(h), U(gdn_qk_heads - 1));
    const dv4 = b.shl(R(dv), 2);
    const state_shared = k.shared_bytes;
    if (batch) k.shared_bytes += gdn_head_dim * columns * 4;
    const base = b.add(R(b.shl(R(h), 16)), R(dv4));
    const plane = if (checkpoint) b.param(3) else V.none;
    const live_base = if (checkpoint) b.add(R(base), R(b.mul(R(plane), U(gdn_recurrent_state_bytes)))) else base;
    const row = b.mov(.u32, U(0));
    if (batch) gdnStateCopy(&b, STATE, state_shared, row, live_base, state_column, state_shift, true, vector);
    const token = if (batch) b.mov(.u32, U(0)) else V.none;
    const count = if (batch) b.param(1) else V.none;
    if (batch) b.loop();
    const qkv_token = if (packed_qkv) b.mul(R(token), U(gdn_packed_qkv_bytes)) else if (batch) b.shl(R(token), 15) else V.none;
    const inner_token = if (batch) b.shl(R(token), 14) else V.none;
    const scalar_token = if (batch) b.mul(R(token), R(b.param(2))) else V.none;
    for (0..gdn_head_dim / columns) |slice| {
        const component = if (slice == 0) local_bytes else b.add(R(local_bytes), U(@intCast(slice * columns * 4)));
        const qhead = b.add(R(b.shl(R(qh), 9)), R(component));
        const qoff = if (batch) b.add(R(qhead), R(qkv_token)) else qhead;
        const query = b.ld(QKV, .f32, R(qoff), 0, 5);
        const key = b.ld(QKV, .f32, R(qoff), 2048 * 4, 5);
        const qk = if (prepared) [2]V{ query, key } else gdnNormalizeQk(&b, dv, query, key);
        b.sts(R(component), q_shared, qk[0], 1);
        b.sts(R(component), k_shared, qk[1], 1);
    }
    b.barrier();

    const h4 = b.shl(R(h), 2);
    const scalar_off = if (batch) b.add(R(h4), R(scalar_token)) else h4;
    const alpha = b.fadd(R(b.ld(ALPHA, .f32, R(scalar_off), 0, 5)), R(b.ld(BIAS, .f32, R(h4), 0, 5)));
    const exponential = b.expCpu(alpha);
    const logarithm = b.op1(.flog2, .f32, R(b.fadd(F(1), R(exponential))));
    const normal = b.fmul(R(logarithm), F(0.6931471805599453));
    const softplus = b.sel(.f32, b.fcmp(.gt, R(alpha), F(20)), R(alpha), R(b.sel(.f32, b.fcmp(.lt, R(alpha), F(-20)), R(exponential), R(normal))));
    const g = b.expCpu(b.fmul(R(b.ld(A, .f32, R(h4), 0, 5)), R(softplus)));
    const beta = b.sigmoid(b.ld(BETA, .f32, R(scalar_off), 0, 5));
    const output_offset = b.add(R(b.shl(R(h), 9)), R(dv4));
    const v_off = if (batch) b.add(R(output_offset), R(qkv_token)) else output_offset;
    const z_off = if (batch) b.add(R(output_offset), R(inner_token)) else output_offset;
    const v = b.ld(QKV, .f32, R(v_off), 4096 * 4, 5);
    const z_input_off = if (packed_qkv) b.add(R(output_offset), R(qkv_token)) else z_off;
    const z = if (split) V.none else b.ld(Z, .f32, R(z_input_off), 0, 5);
    b.set(row, .mov, .u32, U(0), NO, NO);
    const retrieved = b.mov(.f32, F(0));
    b.loop();
    {
        const state_offset = b.add(R(if (batch) state_column else base), R(b.shl(R(row), state_shift)));
        const row4 = b.shl(R(row), 2);
        const packed_cells = if (vector) b.lds(.f32, R(state_offset), state_shared, 4) else V.none;
        const packed_keys = if (vector) b.lds(.f32, R(row4), k_shared, 4) else V.none;
        var previous: [4]V = undefined;
        var keys: [4]V = undefined;
        for (&previous, &keys, 0..) |*cell, *key_at_row, i| {
            const stride: u32 = @intCast(i * columns * 4);
            cell.* = if (vector) common.at(packed_cells, i) else if (batch) b.lds(.f32, R(state_offset), state_shared + stride, 1) else b.ld(STATE, .f32, R(state_offset), stride, 5);
            key_at_row.* = if (vector) common.at(packed_keys, i) else b.lds(.f32, R(row4), k_shared + @as(u32, @intCast(i * 4)), 1);
        }
        for (previous, keys) |cell, key_at_row| {
            const decayed = b.fmul(R(cell), R(g));
            const product = b.fmul(R(key_at_row), R(decayed));
            b.set(retrieved, .fadd, .f32, R(retrieved), R(product), NO);
        }
        b.set(row, .iadd, .u32, R(row), U(4), NO);
        b.brk(b.icmp(.u32, .ge, R(row), U(gdn_head_dim)));
    }
    b.endloop();
    const delta = b.fmul(R(b.fsub(R(v), R(retrieved))), R(beta));
    const mixed = b.mov(.f32, F(0));
    b.set(row, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const state_offset = b.add(R(if (batch) state_column else base), R(b.shl(R(row), state_shift)));
        const row4 = b.shl(R(row), 2);
        const packed_cells = if (vector) b.lds(.f32, R(state_offset), state_shared, 4) else V.none;
        const packed_keys = if (vector) b.lds(.f32, R(row4), k_shared, 4) else V.none;
        const packed_queries = if (vector) b.lds(.f32, R(row4), q_shared, 4) else V.none;
        const packed_next = if (vector) k.vec(.f32, 4) else V.none;
        var previous: [4]V = undefined;
        var keys: [4]V = undefined;
        var queries: [4]V = undefined;
        for (&previous, &keys, &queries, 0..) |*cell, *key_at_row, *query, i| {
            const stride: u32 = @intCast(i * columns * 4);
            const word: u32 = @intCast(i * 4);
            cell.* = if (vector) common.at(packed_cells, i) else if (batch) b.lds(.f32, R(state_offset), state_shared + stride, 1) else b.ld(STATE, .f32, R(state_offset), stride, 5);
            key_at_row.* = if (vector) common.at(packed_keys, i) else b.lds(.f32, R(row4), k_shared + word, 1);
            query.* = if (vector) common.at(packed_queries, i) else b.lds(.f32, R(row4), q_shared + word, 1);
        }
        for (previous, keys, queries, 0..) |cell, key_at_row, query, i| {
            const stride: u32 = @intCast(i * columns * 4);
            const decayed = b.fmul(R(cell), R(g));
            const next = b.fadd(R(decayed), R(b.fmul(R(key_at_row), R(delta))));
            if (vector) b.set(common.at(packed_next, i), .mov, .f32, R(next), NO, NO)
            else if (batch) b.sts(R(state_offset), state_shared + stride, next, 1) else b.st(NEXT, R(state_offset), stride, 5, next);
            const product = b.fmul(R(query), R(next));
            b.set(mixed, .fadd, .f32, R(mixed), R(product), NO);
        }
        if (vector) b.sts(R(state_offset), state_shared, packed_next, 4);
        b.set(row, .iadd, .u32, R(row), U(4), NO);
        b.brk(b.icmp(.u32, .ge, R(row), U(gdn_head_dim)));
    }
    b.endloop();
    if (split) {
        b.st(OUT, R(z_off), 0, 5, mixed);
    } else {
        const total = b.xorReduceDD(b.square(mixed), gdn_head_dim, dv);
        const inverse = b.normInverse(total, F(gdn_head_dim), R(b.as(.f32, b.param(0))));
        const weight = b.ld(NORM, .f32, R(dv4), 0, 5);
        const gate = if (sigmoid_output) b.sigmoid(z) else b.silu(z);
        const outv = b.fmul(R(b.fmul(R(b.fmul(R(mixed), R(inverse))), R(weight))), R(gate));
        b.st(OUT, R(z_off), 0, 5, outv);
    }
    if (batch) {
        b.barrier();
        if (tile_tokens != 0) {
            for (tile_states, 0..) |state, i| {
                b.if_(b.icmp(.u32, .eq, R(token), U(@intCast(i))));
                gdnStateCopy(&b, state, state_shared, row, base, state_column, state_shift, false, vector);
                b.endif();
            }
        }
        if (checkpoint) {
            b.if_(b.icmp(.u32, .eq, R(token), U(0)));
            const checkpoint_base = b.add(R(base), R(b.mul(R(b.sub(U(1), R(plane))), U(gdn_recurrent_state_bytes))));
            gdnStateCopy(&b, STATE, state_shared, row, checkpoint_base, state_column, state_shift, false, vector);
            b.endif();
        }
        b.set(token, .iadd, .u32, R(token), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(token), R(count)));
        b.endloop();
        if (tile_tokens == 0) gdnStateCopy(&b, STATE, state_shared, row, live_base, state_column, state_shift, false, vector);
    }
    try k.finish();
    return k;
}

const gdn_copy_rows = 32;

fn gdnStateCopy(b: *Builder, state: u8, shared: u32, row: V, base: V, column: V, comptime state_shift: u32, comptime load: bool, comptime vector: bool) void {
    b.set(row, .mov, .u32, U(0), NO, NO);
    b.loop();
    const offset = b.shl(R(row), 9);
    const src = b.add(R(base), R(offset));
    const local = b.add(R(column), R(b.shl(R(row), state_shift)));
    if (vector and load) {
        const words = b.k.vec(.f32, 4);
        for (0..4) |i| {
            const value = b.ld(state, .f32, R(src), @intCast(i * gdn_head_dim * 4), 5);
            b.set(common.at(words, i), .mov, .f32, R(value), NO, NO);
        }
        b.sts(R(local), shared, words, 4);
    } else if (vector) {
        const words = b.lds(.f32, R(local), shared, 4);
        for (0..4) |i| b.st(state, R(src), @intCast(i * gdn_head_dim * 4), 5, common.at(words, i));
    } else {
        // Many rows at once: a row a step waits for memory 128 times.
        var values: [gdn_copy_rows]V = undefined;
        for (&values, 0..) |*value, i| {
            const near: u32 = @intCast(i << state_shift);
            const far: u32 = @intCast(i * gdn_head_dim * 4);
            value.* = if (load) b.ld(state, .f32, R(src), far, 5) else b.lds(.f32, R(local), shared + near, 1);
        }
        for (values, 0..) |value, i| {
            const near: u32 = @intCast(i << state_shift);
            const far: u32 = @intCast(i * gdn_head_dim * 4);
            if (load) b.sts(R(local), shared + near, value, 1) else b.st(state, R(src), far, 5, value);
        }
    }
    b.set(row, .iadd, .u32, R(row), U(if (vector) 4 else gdn_copy_rows), NO);
    b.brk(b.icmp(.u32, .ge, R(row), U(gdn_head_dim)));
    b.endloop();
}

pub const argmax_tile = 256;

/// Produce one score and index per 256 logits. Equal scores choose the lowest ID.
/// The second pass collapses the tile results to a single ID.
pub fn greedyArgmax(storage: kir.Storage, caps: gpu.Caps, final: bool) !kir.Kernel {
    const threads = 64;
    var kernel = common.begin(storage, if (final) "qwen35_argmax_final" else "qwen35_argmax_tiles", threads);
    var b = Builder.init(&kernel, caps);
    const scores = kernel.binding();
    const output = kernel.binding();
    kernel.param_words = 1;
    b.needExchange(threads);
    const t = b.tid(0);
    const count = b.param(0);
    const base = if (final) b.mov(.u32, U(0)) else b.mul(R(b.gid(0)), U(argmax_tile));
    const end = if (final) count else b.umin(R(count), R(b.add(R(base), U(argmax_tile))));
    const at = b.add(R(base), R(t));
    const index = b.mov(.u32, R(at));
    const best = b.mov(.f32, F(-std.math.inf(f32)));
    const best_id = b.mov(.u32, U(std.math.maxInt(u32)));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(index), R(end)));
    const addr = b.shl(R(index), if (final) 3 else 2);
    const score = b.ld(scores, .f32, R(addr), 0, 5);
    const id = if (final) b.ld(scores, .u32, R(addr), 4, 5) else index;
    const higher = b.op2(.por, .pred, R(b.fcmp(.gt, R(score), R(best))), R(b.pand(b.fcmp(.eq, R(score), R(best)), b.icmp(.u32, .lt, R(id), R(best_id)))));
    b.set(best, .sel, .f32, R(score), R(best), R(higher));
    b.set(best_id, .sel, .u32, R(id), R(best_id), R(higher));
    b.set(index, .iadd, .u32, R(index), U(threads), NO);
    b.endloop();
    const maximum = b.xorReduce(.fmax, .f32, best, threads, t);
    const candidate = b.sel(.u32, b.fcmp(.eq, R(best), R(maximum)), R(best_id), U(std.math.maxInt(u32)));
    const winner = b.xorReduce(.imin, .u32, candidate, threads, t);
    b.if_(b.icmp(.u32, .eq, R(t), U(0)));
    if (final) {
        b.st(output, U(0), 0, 5, winner);
    } else {
        const dst = b.shl(R(b.gid(0)), 3);
        b.st(output, R(dst), 0, 5, maximum);
        b.st(output, R(dst), 4, 5, winner);
    }
    b.endif();
    try kernel.finish();
    return kernel;
}
