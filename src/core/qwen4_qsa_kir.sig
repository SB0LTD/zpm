//! Qwen4 pooled sparse attention. The index cache stores recent raw keys and
//! completed four-token pools. A pool is normalized and rotated only after
//! all its member keys are available.
const std = @import("std");
const gpu = @import("gpu");
const k = @import("lfm3_kir");
const q = @import("qwen4_plan");
const kir = gpu.kir;
const Builder = k.Builder;
const V = kir.V;
const R = k.R;
const U = k.U;
const F = k.F;
const NO = k.NO;

pub const pool_width = 4;
// A speculative pass can temporarily enter the following pool before it
// commits the current one. Keep both pools until the target is verified.
pub const raw_pool_slots = 2;
pub const selected_pools = q.indexer_top_k / pool_width;
pub const selected_capacity = q.indexer_top_k + pool_width - 1;
pub const sort_page = 2 * selected_pools;
pub const value_chunk = 64;
pub const value_chunks = (selected_capacity + value_chunk - 1) / value_chunk;
pub const score_rows = 4;
/// Prompt slices keep each head's scores on a 16-byte boundary, so the
/// value kernel reads four at a time.
pub const panel_stride = std.mem.alignForward(u32, selected_capacity, 4);
const warp_keys = 32;
pub const score_panel_threads = 128;
pub const score_panel_keys = score_panel_threads / 32 * warp_keys;
pub const value_planes = q.head_size / 64;

/// Normalize an index head and apply the model's 64-dimensional RoPE.
fn normalizeRotate(b: *Builder, value: [2]V, norm: u8, rope: u8, rope_base: V, epsilon: V, t: V) [2]V {
    const total = b.ddAdd(b.square(value[0]), b.square(value[1]));
    const inv = b.normInverse(b.xorReduceDD(total, 64, t), F(q.indexer_width), R(epsilon));
    const address = b.shl(R(t), 2);
    var result: [2]V = undefined;
    for (&result, value, 0..) |*out, x, i| {
        const gamma = b.ld(norm, .f32, R(address), @intCast(i * 64 * 4), 5);
        out.* = b.fmul(R(b.fmul(R(x), R(inv))), R(gamma));
    }
    const partner = b.xorPartner(result[0], 32, t);
    const pair = b.band(R(t), U(31));
    const cs = b.ldv(rope, .f32, R(b.add(R(rope_base), R(b.shl(R(pair), 3)))), 0, 2);
    const own_cos = b.fmul(R(result[0]), R(k.at(cs, 0)));
    const cross_sin = b.fmul(R(partner), R(k.at(cs, 1)));
    result[0] = b.sel(.f32, b.icmp(.u32, .lt, R(t), U(32)), R(b.fsub(R(own_cos), R(cross_sin))), R(b.fadd(R(own_cos), R(cross_sin))));
    return result;
}

/// Bindings: raw query heads, RMS weights, current RoPE, normalized query.
pub fn prepareQuery(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_index_query", 64);
    var b = Builder.init(&kernel, caps);
    const raw = kernel.binding();
    const norm = kernel.binding();
    const rope = kernel.binding();
    const query = kernel.binding();
    kernel.param_words = 1;
    b.needExchange(64);
    const t = b.tid(0);
    const address = b.add(R(b.shl(R(b.gid(0)), 9)), R(b.shl(R(t), 2)));
    const value = [_]V{ b.ld(raw, .f32, R(address), 0, 5), b.ld(raw, .f32, R(address), 64 * 4, 5) };
    const result = normalizeRotate(&b, value, norm, rope, b.mov(.u32, U(0)), b.as(.f32, b.param(0)), t);
    for (result, 0..) |x, i| b.st(query, R(address), @intCast(i * 64 * 4), 5, x);
    try kernel.finish();
    return kernel;
}

/// Bindings: four raw keys for the current pool, RMS weights, RoPE at its first
/// token, persistent normalized pooled keys. Parameters pool index, epsilon.
pub fn poolKey(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return poolKeyImpl(storage, caps, false);
}

/// Keys from known complete pools can be projected together. Queries still
/// restrict their scores and gather to the pools visible at their position.
pub fn poolKeyPanels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return poolKeyImpl(storage, caps, true);
}

fn poolKeyImpl(storage: kir.Storage, caps: gpu.Caps, comptime panels: bool) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_index_pool", 64);
    var b = Builder.init(&kernel, caps);
    const raw = kernel.binding();
    const norm = kernel.binding();
    const rope = kernel.binding();
    const pooled = kernel.binding();
    kernel.param_words = 2;
    b.needExchange(64);
    const t = b.tid(0);
    const first_pool = b.param(0);
    const local = if (panels) b.gid(0) else V.none;
    const pool = if (panels) b.add(R(first_pool), R(local)) else first_pool;
    const thread = b.shl(R(t), 2);
    const base = if (panels) b.add(R(thread), R(b.mul(R(local), U(pool_width * q.indexer_width * 4)))) else thread;
    var values: [2]V = undefined;
    for (&values, 0..) |*value, i| {
        const offset: u32 = @intCast(i * 64 * 4);
        var sum = b.ld(raw, .f32, R(base), offset, 5);
        for (1..pool_width) |member| sum = b.fadd(R(sum), R(b.ld(raw, .f32, R(base), @intCast(member * q.indexer_width * 4 + offset), 5)));
        value.* = b.fmul(R(sum), F(1.0 / @as(f32, pool_width)));
    }
    const result = normalizeRotate(&b, values, norm, rope, b.shl(R(pool), 8), b.as(.f32, b.param(1)), t);
    const address = b.add(R(b.shl(R(pool), 9)), R(b.shl(R(t), 2)));
    for (result, 0..) |x, i| b.st(pooled, R(address), @intCast(i * 64 * 4), 5, x);
    try kernel.finish();
    return kernel;
}

test "prefill pool panels match the causal single-pool writes" {
    const count = 3;
    const start = 2;
    const width = q.indexer_width;
    const raw_per_pool = pool_width * width;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{.insts=&Memory.instructions,.tys=&Memory.types};
    const caps = gpu.interp_caps;
    var raw: [count * raw_per_pool]f32 align(16) = undefined;
    var norm: [width]f32 align(16) = undefined;
    var rope: [(start + count) * 64]f32 align(16) = undefined;
    var expected: [(start + count) * width]u32 align(16) = @splat(0xdeadbeef);
    var actual: [(start + count) * width]u32 align(16) = @splat(0xdeadbeef);
    for (&raw, 0..) |*value, i| value.* = (@as(f32, @floatFromInt(i % 61)) - 30) / 31;
    @memset(&norm, 0.875);
    for (&rope, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i % 19)) / 19;
    var trap: gpu.interp.Trap = .{};
    const epsilon: u32 = @bitCast(@as(f32, 1e-5));
    const single = try poolKey(storage,caps);
    for (0..count) |i| {
        var work = gpu.Work.init(&Memory.scratch);
        _ = try gpu.interp.runKernel(&single,caps,.{1,1,1},&.{
            std.mem.sliceAsBytes(raw[i*raw_per_pool..][0..raw_per_pool]),std.mem.asBytes(&norm),
            std.mem.asBytes(&rope),std.mem.asBytes(&expected),
        },&.{@intCast(start+i),epsilon},&work,&trap);
    }
    const panels = try poolKeyPanels(storage,caps);
    var work = gpu.Work.init(&Memory.scratch);
    _ = try gpu.interp.runKernel(&panels,caps,.{count,1,1},&.{
        std.mem.asBytes(&raw),std.mem.asBytes(&norm),std.mem.asBytes(&rope),std.mem.asBytes(&actual),
    },&.{start,epsilon},&work,&trap);
    try std.testing.expectEqualSlices(u32,&expected,&actual);
}

/// One warp scores one complete pool. Rectify each head's score, sum in
/// head order and scale by the inverse square root of its dimension.
pub fn indexScores(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    const rows = indexScoreRows(caps);
    var kernel = k.begin(storage, "qwen4_index_scores", 32 * rows);
    var b = Builder.init(&kernel, caps);
    const query = kernel.binding();
    const pooled = kernel.binding();
    const scores = kernel.binding();
    kernel.param_words = 1;
    b.needExchange(32);
    const thread = b.tid(0);
    const t = b.band(R(thread), U(31));
    const pool = b.add(R(b.mul(R(b.gid(0)), U(rows))), R(b.shr(R(thread), 5)));
    b.if_(b.icmp(.u32, .lt, R(pool), R(b.param(0))));
    const address = b.shl(R(t), 2);
    const pooled_address = b.add(R(b.shl(R(pool), 9)), R(address));
    var key: [4]V = undefined;
    for (&key, 0..) |*value, i| value.* = b.ld(pooled, .f32, R(pooled_address), @intCast(i * 32 * 4), 5);
    var score = b.mov(.f32, F(0));
    for (0..q.indexer_heads) |head| {
        var dot = b.mov(.f32, F(0));
        for (key, 0..) |value, i| {
            const x = b.ld(query, .f32, R(address), @intCast(head * q.indexer_width * 4 + i * 32 * 4), 5);
            dot = b.fadd(R(dot), R(b.fmul(R(x), R(value))));
        }
        const head_score = b.xorReduce(.fadd, .f32, dot, 32, t);
        score = b.fadd(R(score), R(b.fmax(F(0), R(head_score))));
    }
    b.if_(b.icmp(.u32, .eq, R(t), U(0)));
    b.st(scores, R(b.shl(R(pool), 2)), 0, 5, b.fmul(R(score), F(1.0 / @sqrt(@as(f32, q.indexer_width)))));
    b.endif();
    b.endif();
    try kernel.finish();
    return kernel;
}

pub fn indexScoreRows(caps: gpu.Caps) u32 {
    return if (caps.subgroup == 32 and caps.max_group >= 128) 4 else 1;
}

/// A warp scores one key row against all query heads that share it.
/// Each head retains the scalar kernel's lane and reduction order.
pub fn attentionScoresTiled(storage: kir.Storage, caps: gpu.Caps, comptime query_rows: u32) !kir.Kernel {
    const heads_per_key = q.attention_heads / q.kv_heads;
    const lanes = 32;
    if (caps.subgroup != lanes or caps.max_group < lanes * score_rows) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_attention_scores_tiled", lanes * score_rows);
    var b = Builder.init(&kernel, caps);
    const query = kernel.binding();
    const keys = kernel.binding();
    const scores = kernel.binding();
    kernel.param_words = 3;
    const thread = b.tid(0);
    const lane = b.band(R(thread), U(lanes - 1));
    const row = b.add(R(b.mul(R(b.gid(0)), U(score_rows))), R(b.shr(R(thread), 5)));
    const kv_head = b.gid(1);
    const stride = b.param(0);
    b.if_(b.icmp(.u32, .le, R(row), R(b.param(1))));
    const channel = b.shl(R(lane), 2);
    const key_row = b.add(R(b.mul(R(kv_head), R(stride))), R(row));
    const key_address = b.add(R(b.shl(R(key_row), 10)), R(channel));
    const first_head = b.mul(R(kv_head), U(heads_per_key));
    const query_address = b.add(R(b.shl(R(first_head), 10)), R(channel));
    var dots: [query_rows][heads_per_key]V = undefined;
    for (&dots) |*tile_row| for (tile_row) |*dot| {
        dot.* = b.mov(.f32, F(0));
    };
    for (0..q.head_size / lanes) |segment| {
        const offset: u32 = @intCast(segment * lanes * 4);
        const key = b.ld(keys, .f32, R(key_address), offset, 5);
        for (dots, 0..) |tile_row, token| for (tile_row, 0..) |dot, head| {
            const query_offset: u32 = @intCast((token * q.attention_heads + head) * q.head_size * 4);
            const q_value = b.ld(query, .f32, R(query_address), offset + query_offset, 5);
            b.set(dot, .fadd, .f32, R(dot), R(b.fmul(R(q_value), R(key))), NO);
        };
    }
    var reduced: [query_rows][heads_per_key]V = undefined;
    for (&reduced, dots) |*scores_row, dots_row| for (scores_row, dots_row) |*score, dot| {
        score.* = b.fmul(R(b.xorReduce(.fadd, .f32, dot, lanes, thread)), F(0.0625));
    };
    b.if_(b.icmp(.u32, .eq, R(lane), U(0)));
    for (reduced, 0..) |scores_row, token| for (scores_row, 0..) |score, h| {
        const head = b.add(R(first_head), U(@intCast(token * q.attention_heads + h)));
        const destination = b.shl(R(b.add(R(b.mul(R(head), R(stride))), R(row))), 2);
        b.st(scores, R(destination), 0, 5, score);
    };
    b.endif();
    b.endif();
    try kernel.finish();
    return kernel;
}

const sort_threads = 256;

/// Scores for a whole prompt slice. One warp keeps a query row's eight
/// heads in registers and streams its keys, so a key costs one load per
/// segment instead of one plus the queries. The first three reduction
/// spans carry eight heads at once, pairing the same lanes in the same
/// order as `attentionScoresTiled`, so every score keeps its bits.
/// Grid: key blocks, KV heads, query rows. Parameters: KV stride, last
/// position any row sees, score stride.
pub fn attentionScorePanels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    const heads = q.attention_heads / q.kv_heads;
    const lanes = 32;
    const segments = q.head_size / lanes;
    if (caps.subgroup != lanes or caps.max_group < score_panel_threads) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_attention_score_panels", score_panel_threads);
    var b = Builder.init(&kernel, caps);
    const query = kernel.binding();
    const keys = kernel.binding();
    const scores = kernel.binding();
    kernel.param_words = 3;
    const thread = b.tid(0);
    const lane = b.band(R(thread), U(lanes - 1));
    const channel = b.shl(R(lane), 2);
    const position = b.add(R(b.mul(R(b.gid(0)), U(score_panel_keys))), R(b.mul(R(b.shr(R(thread), 5)), U(warp_keys))));
    const limit = b.add(R(b.param(1)), U(1));
    const end = b.umin(R(limit), R(b.add(R(position), U(warp_keys))));
    const kv_head = b.gid(1);
    const first_head = b.add(R(b.mul(R(b.gid(2)), U(q.attention_heads))), R(b.mul(R(kv_head), U(heads))));
    const query_address = b.add(R(b.shl(R(first_head), 10)), R(channel));
    var queries: [segments][heads]V = undefined;
    for (&queries, 0..) |*segment, i| for (segment, 0..) |*value, head| {
        value.* = b.ld(query, .f32, R(query_address), @intCast(i * lanes * 4 + head * q.head_size * 4), 5);
    };
    const key_base = b.mul(R(kv_head), R(b.param(0)));
    const score_head = b.add(R(first_head), R(b.band(R(lane), U(heads - 1))));
    const score_base = b.mul(R(score_head), R(b.shl(R(b.param(2)), 2)));
    var odd: [3]V = undefined;
    for (&odd, 0..) |*bit, i| bit.* = b.icmp(.u32, .ne, R(b.band(R(lane), U(@as(u32, 1) << @intCast(i)))), U(0));
    const row = b.mov(.u32, R(position));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(row), R(end)));
    const key_address = b.add(R(b.shl(R(b.add(R(key_base), R(row))), 10)), R(channel));
    var dots: [heads]V = undefined;
    for (&dots) |*dot| dot.* = b.mov(.f32, F(0));
    for (queries, 0..) |segment, i| {
        const key = b.ld(keys, .f32, R(key_address), @intCast(i * lanes * 4), 5);
        for (&dots, segment) |*dot, value| dot.* = b.fadd(R(dot.*), R(b.fmul(R(value), R(key))));
    }
    var live: usize = heads;
    for (odd, 0..) |bit, step| {
        live /= 2;
        for (0..live) |i| {
            const own = b.sel(.f32, bit, R(dots[i * 2 + 1]), R(dots[i * 2]));
            const other = b.sel(.f32, bit, R(dots[i * 2]), R(dots[i * 2 + 1]));
            dots[i] = b.fadd(R(own), R(b.xorPartner(other, @as(u32, 1) << @intCast(step), thread)));
        }
    }
    var total = dots[0];
    for ([_]u32{ 8, 16 }) |span| total = b.fadd(R(total), R(b.xorPartner(total, span, thread)));
    const score = b.fmul(R(total), F(0.0625));
    b.if_(b.icmp(.u32, .lt, R(lane), U(heads)));
    b.st(scores, R(b.add(R(score_base), R(b.shl(R(row), 2)))), 0, 5, score);
    b.endif();
    b.set(row, .iadd, .u32, R(row), U(1), NO);
    b.endloop();
    try kernel.finish();
    return kernel;
}

fn not(b: *Builder, value: V) V { return b.op1(.pnot, .pred, R(value)); }
fn either(b: *Builder, a: V, x: V) V { return b.op2(.por, .pred, R(a), R(x)); }

/// Sort pairs in shared memory. All reads of a comparison stage complete
/// before any write, so each pair can be updated without atomics.
fn sortShared(b: *Builder, comptime count: u32, comptime merge_only: bool, comptime by_id: bool) void {
    const t = b.tid(0);
    const width = b.mov(.u32, U(if (merge_only) count else 2));
    b.loop();
    const distance = b.mov(.u32, R(b.shr(R(width), 1)));
    b.loop();
    var new_score: [count / sort_threads]V = undefined;
    var new_id: [count / sort_threads]V = undefined;
    for (&new_score, &new_id, 0..) |*score, *id, i| {
        const index = b.add(R(t), U(@intCast(i * sort_threads)));
        const partner = b.op2(.xor, .u32, R(index), R(distance));
        const address = b.shl(R(index), 2);
        const partner_address = b.shl(R(partner), 2);
        const own_score = b.lds(.f32, R(address), 0, 1);
        const other_score = b.lds(.f32, R(partner_address), 0, 1);
        const own_id = b.lds(.u32, R(address), count * 4, 1);
        const other_id = b.lds(.u32, R(partner_address), count * 4, 1);
        const other_id_first = b.icmp(.u32, .lt, R(other_id), R(own_id));
        const own_id_first = b.icmp(.u32, .lt, R(own_id), R(other_id));
        const equal = if (by_id) V.none else b.fcmp(.eq, R(own_score), R(other_score));
        const other_better = if (by_id) other_id_first else either(b, b.fcmp(.gt, R(other_score), R(own_score)), b.pand(equal, other_id_first));
        const own_better = if (by_id) own_id_first else either(b, b.fcmp(.gt, R(own_score), R(other_score)), b.pand(equal, own_id_first));
        const low = b.icmp(.u32, .eq, R(b.band(R(index), R(distance))), U(0));
        const forward = b.icmp(.u32, .eq, R(b.band(R(index), R(width))), U(0));
        const best = either(b, b.pand(low, forward), b.pand(not(b, low), not(b, forward)));
        const take = either(b, b.pand(best, other_better), b.pand(not(b, best), own_better));
        score.* = b.sel(.f32, take, R(other_score), R(own_score));
        id.* = b.sel(.u32, take, R(other_id), R(own_id));
    }
    b.barrier();
    for (new_score, new_id, 0..) |score, id, i| {
        const address = b.shl(R(b.add(R(t), U(@intCast(i * sort_threads)))), 2);
        b.sts(R(address), 0, score, 1);
        b.sts(R(address), count * 4, id, 1);
    }
    b.barrier();
    b.set(distance, .shr, .u32, R(distance), U(1), NO);
    b.brk(b.icmp(.u32, .eq, R(distance), U(0)));
    b.endloop();
    b.set(width, .shl, .u32, R(width), U(1), NO);
    b.brk(b.icmp(.u32, .gt, R(width), U(count)));
    b.endloop();
}

/// Sort pools in pages of 1,024, keeping the best 512 in each page.
/// Bindings: scores, interleaved (score,id) lists. Parameter: pool count.
pub fn selectPages(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < sort_page * 8 or caps.max_group < sort_threads) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_index_select_pages", sort_threads);
    var b = Builder.init(&kernel, caps);
    const scores = kernel.binding();
    const output = kernel.binding();
    kernel.param_words = 1;
    kernel.shared_bytes = sort_page * 8;
    const t = b.tid(0);
    const page = b.gid(0);
    for (0..sort_page / sort_threads) |i| {
        const index = b.add(R(t), U(@intCast(i * sort_threads)));
        const pool = b.add(R(b.mul(R(page), U(sort_page))), R(index));
        const score = b.mov(.f32, F(-std.math.inf(f32)));
        const id = b.mov(.u32, U(0xffffffff));
        b.if_(b.icmp(.u32, .lt, R(pool), R(b.param(0))));
        b.set(score, .mov, .f32, R(b.ld(scores, .f32, R(b.shl(R(pool), 2)), 0, 5)), NO, NO);
        b.set(id, .mov, .u32, R(pool), NO, NO);
        b.endif();
        const address = b.shl(R(index), 2);
        b.sts(R(address), 0, score, 1);
        b.sts(R(address), sort_page * 4, id, 1);
    }
    b.barrier();
    sortShared(&b, sort_page, false, false);
    storePage(&b, output, page, t);
    try kernel.finish();
    return kernel;
}

fn storePage(b: *Builder, output: u8, page: V, t: V) void {
    for (0..selected_pools / sort_threads) |i| {
        const index = b.add(R(t), U(@intCast(i * sort_threads)));
        const address = b.shl(R(index), 2);
        const score = b.lds(.f32, R(address), 0, 1);
        const id = b.lds(.u32, R(address), sort_page * 4, 1);
        const destination = b.shl(R(b.add(R(b.mul(R(page), U(selected_pools))), R(index))), 3);
        b.st(output, R(destination), 0, 5, score);
        b.st(output, R(destination), 4, 5, id);
    }
}

/// Merge each pair of descending 512-entry lists into one descending list.
/// An unpaired final input list is padded with negative-infinity entries.
pub fn mergePages(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < sort_page * 8 or caps.max_group < sort_threads) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_index_merge_pages", sort_threads);
    var b = Builder.init(&kernel, caps);
    const input = kernel.binding();
    const output = kernel.binding();
    kernel.param_words = 1;
    kernel.shared_bytes = sort_page * 8;
    const t = b.tid(0);
    const page = b.gid(0);
    for (0..sort_page / sort_threads) |i| {
        const index = b.add(R(t), U(@intCast(i * sort_threads)));
        const right = i >= selected_pools / sort_threads;
        const source_page = b.add(R(b.shl(R(page), 1)), U(@intFromBool(right)));
        const source_index = if (right) b.sub(U(sort_page - 1), R(index)) else index;
        const source = b.shl(R(b.add(R(b.mul(R(source_page), U(selected_pools))), R(source_index))), 3);
        const score = b.mov(.f32, F(-std.math.inf(f32)));
        const id = b.mov(.u32, U(0xffffffff));
        b.if_(b.icmp(.u32, .lt, R(source_page), R(b.param(0))));
        b.set(score, .mov, .f32, R(b.ld(input, .f32, R(source), 0, 5)), NO, NO);
        b.set(id, .mov, .u32, R(b.ld(input, .u32, R(source), 4, 5)), NO, NO);
        b.endif();
        const address = b.shl(R(index), 2);
        b.sts(R(address), 0, score, 1);
        b.sts(R(address), sort_page * 4, id, 1);
    }
    b.barrier();
    sortShared(&b, sort_page, true, false);
    storePage(&b, output, page, t);
    try kernel.finish();
    return kernel;
}

/// The final top-scoring pool list is sorted by cache position. The
/// attention reduction subsequently visits selected tokens in causal order.
pub fn orderSelected(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    if (caps.shared_bytes < selected_pools * 8 or caps.max_group < sort_threads) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_index_order_selected", sort_threads);
    var b = Builder.init(&kernel, caps);
    const input = kernel.binding();
    const output = kernel.binding();
    kernel.shared_bytes = selected_pools * 8;
    const t = b.tid(0);
    for (0..selected_pools / sort_threads) |i| {
        const index = b.add(R(t), U(@intCast(i * sort_threads)));
        const address = b.shl(R(index), 2);
        const id = b.ld(input, .u32, R(b.shl(R(index), 3)), 4, 5);
        b.sts(R(address), 0, b.mov(.f32, F(0)), 1);
        b.sts(R(address), selected_pools * 4, id, 1);
    }
    b.barrier();
    sortShared(&b, selected_pools, false, true);
    for (0..selected_pools / sort_threads) |i| {
        const index = b.add(R(t), U(@intCast(i * sort_threads)));
        const address = b.shl(R(index), 2);
        b.st(output, R(address), 0, 5, b.lds(.u32, R(address), selected_pools * 4, 1));
    }
    try kernel.finish();
    return kernel;
}

/// Cache bytes are token-major Q8_0 with separately stored F16-rounded
/// scales. Expand only the selected K/V rows into the compact F32 layout
/// used by the existing attention kernels (all fitting rows or top pools
/// and the incomplete causal tail).
pub fn gatherKV(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gatherKvCore(storage, caps, false);
}

pub fn gatherTieredKV(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return gatherKvCore(storage, caps, true);
}

fn gatherKvCore(storage: kir.Storage, caps: gpu.Caps, comptime tiered: bool) !kir.Kernel {
    const rows = gatherRows(caps);
    var kernel = k.begin(storage, "qwen4_index_gather_kv", 64 * rows);
    var b = Builder.init(&kernel, caps);
    const values = kernel.binding();
    const scales = kernel.binding();
    const pools = kernel.binding();
    const output = kernel.binding();
    const host_values = if (tiered) kernel.binding() else values;
    const host_scales = if (tiered) kernel.binding() else scales;
    kernel.param_words = if (tiered) 5 else 4;
    const thread = b.tid(0);
    const position = b.add(R(b.mul(R(b.gid(0)), U(rows))), R(b.shr(R(thread), 6)));
    const plane = b.gid(1);
    const t = b.band(R(thread), U(63));
    b.if_(b.icmp(.u32, .lt, R(position), R(b.param(3))));
    const source_pos = b.mov(.u32, R(position));
    b.if_(b.icmp(.u32, .ne, R(b.param(0)), U(0)));
    b.if_(b.icmp(.u32, .lt, R(position), U(q.indexer_top_k)));
    const pool = b.ld(pools, .u32, R(b.band(R(position), U(0xfffffffc))), 0, 5);
    b.set(source_pos, .iadd, .u32, R(b.shl(R(pool), 2)), R(b.band(R(position), U(3))), NO);
    b.else_();
    b.set(source_pos, .iadd, .u32, R(b.shl(R(b.param(1)), 2)), R(b.sub(R(position), U(q.indexer_top_k))), NO);
    b.endif();
    b.endif();
    const host = if (tiered) b.icmp(.u32, .ge, R(source_pos), R(b.param(4))) else V.none;
    const position_in_tier = if (tiered) b.sel(.u32, host, R(b.sub(R(source_pos), R(b.param(4)))), R(source_pos)) else source_pos;
    const source_row = b.add(R(b.mul(R(position_in_tier), U(2 * q.kv_heads))), R(plane));
    const source_address = b.add(R(b.shl(R(source_row), 8)), R(b.shl(R(t), 2)));
    const scale_address = b.add(R(b.shl(R(source_row), 5)), R(b.shl(R(b.shr(R(t), 3)), 2)));
    const packed_values = b.reg(.u32);
    const scale = b.reg(.f32);
    if (tiered) {
        b.if_(host);
        b.set(packed_values, .mov, .u32, R(b.ld(host_values, .u32, R(source_address), 0, 5)), NO, NO);
        b.set(scale, .mov, .f32, R(b.ld(host_scales, .f32, R(scale_address), 0, 5)), NO, NO);
        b.else_();
    }
    b.set(packed_values, .mov, .u32, R(b.ld(values, .u32, R(source_address), 0, 5)), NO, NO);
    b.set(scale, .mov, .f32, R(b.ld(scales, .f32, R(scale_address), 0, 5)), NO, NO);
    if (tiered) b.endif();
    const destination_row = b.add(R(b.mul(R(plane), R(b.param(2)))), R(position));
    const destination = b.add(R(b.shl(R(destination_row), 10)), R(b.shl(R(t), 4)));
    for (0..4) |i| {
        const integer = b.bfeS(R(b.as(.i32, packed_values)), U(@intCast(i * 8)), 8);
        b.st(output, R(destination), @intCast(i * 4), 5, b.fmul(R(b.i2f(integer)), R(scale)));
    }
    b.endif();
    try kernel.finish();
    return kernel;
}

pub fn gatherRows(caps: gpu.Caps) u32 {
    return if (caps.max_group >= 256) 4 else 1;
}

/// Evaluate the exponentials with four times as many lanes. Each 64-lane
/// stripe then accumulates in the original order, preserving the FP32 sum.
pub fn attentionSoftmaxWide(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionSoftmaxCore(storage, caps, false);
}

/// One query row per second grid axis, each with one more visible position
/// than the row before it.
pub fn attentionSoftmaxPanels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return attentionSoftmaxCore(storage, caps, true);
}

fn attentionSoftmaxCore(storage: kir.Storage, caps: gpu.Caps, comptime panels: bool) !kir.Kernel {
    const threads = 256;
    const stripe = 64;
    const values_bytes = std.mem.alignForward(u32, selected_capacity * 4, 16);
    if (caps.max_group < threads or caps.shared_bytes < values_bytes + threads * 8) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_attention_softmax_wide", threads);
    kernel.shared_bytes = values_bytes;
    var b = Builder.init(&kernel, caps);
    const scores = kernel.binding();
    kernel.param_words = 3;
    b.needExchange(threads);
    const t = b.tid(0);
    const lane = b.band(R(t), U(stripe - 1));
    const position = if (panels) b.add(R(b.param(1)), R(b.gid(1))) else b.param(1);
    const count = b.add(R(position), U(1));
    const head = if (panels) b.add(R(b.gid(0)), R(b.mul(R(b.gid(1)), U(q.attention_heads)))) else b.gid(0);
    const base = b.shl(R(b.mul(R(head), R(b.param(0)))), 2);
    const passes = b.shr(R(b.add(R(count), U(threads - 1))), 8);
    const pass = b.mov(.u32, U(0));
    const maximum = b.mov(.f32, F(-std.math.inf(f32)));

    b.loop();
    {
        const row = b.add(R(b.shl(R(pass), 8)), R(t));
        const offset = b.shl(R(b.umin(R(row), R(position))), 2);
        const score = b.ld(scores, .f32, R(b.add(R(base), R(offset))), 0, 5);
        b.set(maximum, .sel, .f32, R(b.fmax(R(maximum), R(score))), R(maximum), R(b.icmp(.u32, .lt, R(row), R(count))));
        b.set(pass, .iadd, .u32, R(pass), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(pass), R(passes)));
    }
    b.endloop();
    const top = b.xorReduce(.fmax, .f32, maximum, threads, t);

    b.set(pass, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const row = b.add(R(b.shl(R(pass), 8)), R(t));
        const offset = b.shl(R(b.umin(R(row), R(position))), 2);
        const score = b.ld(scores, .f32, R(b.add(R(base), R(offset))), 0, 5);
        const value = b.expCpu(b.fsub(R(score), R(top)));
        b.if_(b.icmp(.u32, .lt, R(row), R(count)));
        b.sts(R(offset), 0, value, 1);
        b.endif();
        b.set(pass, .iadd, .u32, R(pass), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(pass), R(passes)));
    }
    b.endloop();
    b.barrier();

    const stripe_passes = b.shr(R(b.add(R(count), U(stripe - 1))), 6);
    const sum = b.mov(.f32, F(0));
    b.set(pass, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const row = b.add(R(b.shl(R(pass), 6)), R(lane));
        const offset = b.shl(R(b.umin(R(row), R(position))), 2);
        const value = b.lds(.f32, R(offset), 0, 1);
        b.if_(b.icmp(.u32, .lt, R(row), R(count)));
        b.set(sum, .fadd, .f32, R(sum), R(value), NO);
        b.endif();
        b.set(pass, .iadd, .u32, R(pass), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(pass), R(stripe_passes)));
    }
    b.endloop();
    const inverse = b.fdiv(F(1), R(b.xorReduce(.fadd, .f32, sum, stripe, t)));
    b.set(pass, .mov, .u32, U(0), NO, NO);
    b.loop();
    {
        const row = b.add(R(b.shl(R(pass), 8)), R(t));
        const offset = b.shl(R(b.umin(R(row), R(position))), 2);
        const value = b.fmul(R(b.lds(.f32, R(offset), 0, 1)), R(inverse));
        b.if_(b.icmp(.u32, .lt, R(row), R(count)));
        b.st(scores, R(b.add(R(base), R(offset))), 0, 5, value);
        b.endif();
        b.set(pass, .iadd, .u32, R(pass), U(1), NO);
        b.brk(b.icmp(.u32, .ge, R(pass), R(passes)));
    }
    b.endloop();
    try kernel.finish();
    return kernel;
}

/// Where a word looks back at, for whoever watches: of every row of the
/// softmax the mean of all heads. When the rows are those of chosen pools
/// (`sparse`), the pools stand after them.
pub const seen_pools_at = std.mem.alignForward(u32, selected_capacity, 4);
pub const seen_words = seen_pools_at + selected_pools;
pub fn attentionSeen(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_attention_seen", 32);
    var b = Builder.init(&kernel, caps);
    const scores = kernel.binding();
    const pools = kernel.binding();
    const output = kernel.binding();
    // The stride of a head, the rows, sparse.
    kernel.param_words = 3;
    const row = b.add(R(b.shl(R(b.gid(0)), 5)), R(b.tid(0)));
    const place = b.shl(R(row), 2);
    b.if_(b.icmp(.u32, .lt, R(row), R(b.param(1))));
    var sum = b.mov(.f32, F(0));
    for (0..q.attention_heads) |head| {
        const from = b.add(R(b.shl(R(b.mul(R(b.param(0)), U(@intCast(head)))), 2)), R(place));
        sum = b.fadd(R(sum), R(b.ld(scores, .f32, R(from), 0, 5)));
    }
    b.st(output, R(place), 0, 5, b.fmul(R(sum), F(1.0 / @as(f32, q.attention_heads))));
    b.endif();
    b.if_(b.icmp(.u32, .ne, R(b.param(2)), U(0)));
    b.if_(b.icmp(.u32, .lt, R(row), U(selected_pools)));
    b.st(output, R(place), seen_pools_at * 4, 5, b.ld(pools, .u32, R(place), 0, 5));
    b.endif();
    b.endif();
    try kernel.finish();
    return kernel;
}

/// Values from each selected tile accumulate independently. The ordered
/// second pass finishes the gated attention output.
/// Rows a value sum loads at once.
const value_ahead = 8;

pub fn valuePartials(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_attention_value_partials", 64);
    var b = Builder.init(&kernel, caps);
    const kv = kernel.binding();
    const scores = kernel.binding();
    const partial = kernel.binding();
    kernel.param_words = 2;
    const stride = b.param(0);
    const rows = b.param(1);
    const head = b.gid(0);
    const tile = b.gid(1);
    const kv_head = b.shr(R(head), std.math.log2_int(u32, q.attention_heads / q.kv_heads));
    const value_base = b.mul(R(b.add(R(kv_head), U(q.kv_heads))), R(stride));
    const score_base = b.mul(R(head), R(stride));
    const first = b.mul(R(tile), U(value_chunk));
    const end = b.umin(R(rows), R(b.add(R(first), U(value_chunk))));
    const pos = b.mov(.u32, R(first));
    const channel = b.shl(R(b.tid(0)), 2);
    var values: [4]V = undefined;
    for (&values) |*v| v.* = b.mov(.f32, F(0));
    const Steps = struct {
        kv: u8,
        scores: u8,
        value_base: V,
        score_base: V,
        channel: V,
        sums: [4]V,

        /// `ahead` rows from `at` on: every load is out before the first
        /// sum waits for one, and the sums keep the rows' order.
        fn run(s: @This(), d: *Builder, at: V, comptime ahead: u32) void {
            const address = d.add(R(d.shl(R(d.add(R(s.value_base), R(at))), 10)), R(s.channel));
            const score_at = d.shl(R(d.add(R(s.score_base), R(at))), 2);
            var weights: [ahead]V = undefined;
            var cells: [ahead][4]V = undefined;
            for (&weights, &cells, 0..) |*weight, *row, i| {
                weight.* = d.ld(s.scores, .f32, R(score_at), @intCast(i * 4), 5);
                for (row, 0..) |*cell, j| cell.* = d.ld(s.kv, .f32, R(address), @intCast(i * 1024 + j * 64 * 4), 5);
            }
            for (weights, cells) |weight, row| for (s.sums, row) |sum, cell| {
                d.set(sum, .fadd, .f32, R(sum), R(d.fmul(R(weight), R(cell))), NO);
            };
            d.set(at, .iadd, .u32, R(at), U(ahead), NO);
        }
    };
    const steps: Steps = .{ .kv = kv, .scores = scores, .value_base = value_base, .score_base = score_base, .channel = channel, .sums = values };
    b.loop();
    b.brk(b.icmp(.u32, .gt, R(b.add(R(pos), U(value_ahead))), R(end)));
    steps.run(&b, pos, value_ahead);
    b.endloop();
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(pos), R(end)));
    steps.run(&b, pos, 1);
    b.endloop();
    const output_row = b.add(R(b.mul(R(head), U(value_chunks))), R(tile));
    const output_address = b.add(R(b.shl(R(output_row), 10)), R(channel));
    for (values, 0..) |v, i| b.st(partial, R(output_address), @intCast(i * 64 * 4), 5, v);
    try kernel.finish();
    return kernel;
}

pub fn reduceValues(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_attention_reduce_values", 64);
    var b = Builder.init(&kernel, caps);
    const partial = kernel.binding();
    const qkv = kernel.binding();
    const output = kernel.binding();
    kernel.param_words = 1;
    const head = b.gid(0);
    const channel = b.shl(R(b.tid(0)), 2);
    const first = b.mul(R(head), U(value_chunks));
    const tile = b.mov(.u32, U(0));
    var values: [4]V = undefined;
    for (&values) |*v| v.* = b.mov(.f32, F(0));
    b.loop();
    const address = b.add(R(b.shl(R(b.add(R(first), R(tile))), 10)), R(channel));
    for (values, 0..) |v, i| b.set(v, .fadd, .f32, R(v), R(b.ld(partial, .f32, R(address), @intCast(i * 64 * 4), 5)), NO);
    b.set(tile, .iadd, .u32, R(tile), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(tile), R(b.param(0))));
    b.endloop();
    const gate = b.add(R(b.shl(R(head), 11)), R(channel));
    const destination = b.add(R(b.shl(R(head), 10)), R(channel));
    for (values, 0..) |v, i| {
        const g = b.ld(qkv, .f32, R(gate), @intCast(q.head_size * 4 + i * 64 * 4), 5);
        b.st(output, R(destination), @intCast(i * 64 * 4), 5, b.fmul(R(v), R(b.sigmoid(g))));
    }
    try kernel.finish();
    return kernel;
}

/// `valuePartials` and `reduceValues` in one pass over a prompt slice. All
/// heads of a KV head share each value load, and scores arrive four
/// positions at a time. Every 64-position chunk is still summed on its own
/// and then added to the total, so the FP32 result is unchanged. A position
/// past the causal prefix contributes zero, which no sum starting at +0 can
/// observe. Each group owns one 64-channel plane, which keeps the grid wide
/// enough to fill the GPU. Grid: KV heads, query rows, planes. Parameters:
/// KV stride, visible positions of the first row, bytes per projected row,
/// score stride.
pub fn attentionValuePanels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    const heads = q.attention_heads / q.kv_heads;
    var kernel = k.begin(storage, "qwen4_attention_value_panels", 64);
    var b = Builder.init(&kernel, caps);
    const kv = kernel.binding();
    const scores = kernel.binding();
    const qkv = kernel.binding();
    const output = kernel.binding();
    kernel.param_words = 4;
    const kv_head = b.gid(0);
    const query_row = b.gid(1);
    const visible = b.add(R(b.param(1)), R(query_row));
    const last = b.sub(R(visible), U(1));
    const channel = b.add(R(b.shl(R(b.gid(2)), 8)), R(b.shl(R(b.tid(0)), 2)));
    const value_base = b.mul(R(b.add(R(kv_head), U(q.kv_heads))), R(b.param(0)));
    const first_head = b.mul(R(kv_head), U(heads));
    const score_head = b.add(R(b.mul(R(query_row), U(q.attention_heads))), R(first_head));
    var bases: [heads]V = undefined;
    var totals: [heads]V = undefined;
    var sums: [heads]V = undefined;
    for (&bases, &totals, &sums, 0..) |*base, *total, *sum, head| {
        base.* = b.mul(R(b.add(R(score_head), U(@intCast(head)))), R(b.shl(R(b.param(3)), 2)));
        total.* = b.mov(.f32, F(0));
        sum.* = b.reg(.f32);
    }
    const pos = b.mov(.u32, U(0));
    b.loop();
    for (sums) |sum| b.set(sum, .mov, .f32, F(0), NO, NO);
    const chunk_end = b.umin(R(visible), R(b.add(R(pos), U(value_chunk))));
    b.loop();
    {
        var values: [4]V = undefined;
        var live: [4]V = undefined;
        for (&values, &live, 0..) |*value, *inside, i| {
            const at = if (i == 0) pos else b.add(R(pos), U(@intCast(i)));
            inside.* = b.icmp(.u32, .lt, R(at), R(visible));
            const row = b.add(R(value_base), R(if (i == 0) at else b.umin(R(at), R(last))));
            value.* = b.ld(kv, .f32, R(b.add(R(b.shl(R(row), 10)), R(channel))), 0, 5);
        }
        const offset = b.shl(R(pos), 2);
        for (bases, sums) |base, sum| {
            const loaded = b.ldv(scores, .f32, R(b.add(R(base), R(offset))), 0, 4);
            for (values, live, 0..) |value, inside, i| {
                const score = if (i == 0) k.at(loaded, 0) else b.sel(.f32, inside, R(k.at(loaded, @intCast(i))), F(0));
                b.set(sum, .fadd, .f32, R(sum), R(b.fmul(R(score), R(value))), NO);
            }
        }
        b.set(pos, .iadd, .u32, R(pos), U(4), NO);
        b.brk(b.icmp(.u32, .ge, R(pos), R(chunk_end)));
    }
    b.endloop();
    for (totals, sums) |total, sum| b.set(total, .fadd, .f32, R(total), R(sum), NO);
    b.brk(b.icmp(.u32, .ge, R(pos), R(visible)));
    b.endloop();
    const gate_row = b.add(R(b.mul(R(query_row), R(b.param(2)))), R(channel));
    const out_row = b.add(R(b.mul(R(query_row), U(q.attention_heads * q.head_size * 4))), R(channel));
    for (totals, 0..) |value, h| {
        const head = b.add(R(first_head), U(@intCast(h)));
        const g = b.ld(qkv, .f32, R(b.add(R(gate_row), R(b.shl(R(head), 11)))), q.head_size * 4, 5);
        b.st(output, R(b.add(R(out_row), R(b.shl(R(head), 10)))), 0, 5, b.fmul(R(value), R(b.sigmoid(g))));
    }
    try kernel.finish();
    return kernel;
}

test "prompt attention panels keep every bit of the row-by-row chain" {
    const rows = 6;
    const first = 318; // Crosses a 64-position chunk edge inside the slice.
    const stride = selected_capacity;
    const attention = q.attention_heads * q.head_size;
    const kv_width = q.kv_heads * q.head_size;
    const qkv_width = 2 * attention + 2 * kv_width;
    const Memory = struct {
        var instructions: [16384]kir.Inst = undefined;
        var types: [16384]kir.Ty = undefined;
        var work: [16 << 20]u8 align(64) = undefined;
        var queries: [rows * attention]f32 align(16) = undefined;
        var kv: [2 * kv_width * stride]f32 align(16) = undefined;
        var qkv: [rows * qkv_width]f32 align(16) = undefined;
        var scores: [rows * q.attention_heads * panel_stride]f32 align(16) = undefined;
        var row_scores: [3 * q.attention_heads * stride]f32 align(16) = undefined;
        var partials: [q.attention_heads * value_chunks * q.head_size]f32 align(16) = undefined;
        var expected: [rows * attention]f32 align(16) = undefined;
        var actual: [rows * attention]f32 align(16) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var prng = std.Random.DefaultPrng.init(0x51a5);
    const random = prng.random();
    for (&Memory.queries) |*x| x.* = random.float(f32) * 2 - 1;
    for (&Memory.kv) |*x| x.* = random.float(f32) * 2 - 1;
    for (&Memory.qkv) |*x| x.* = random.float(f32) * 6 - 3;
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    var trap: gpu.interp.Trap = .{};
    const Run = struct {
        fn go(kernel: kir.Kernel, c: gpu.Caps, groups: [3]u32, buffers: []const []u8, params: []const u32, t: *gpu.interp.Trap) !void {
            var work = gpu.Work.init(&Memory.work);
            _ = try gpu.interp.runKernel(&kernel, c, groups, buffers, params, &work, t);
        }
    };
    const bytes = std.mem.sliceAsBytes;
    for (0..rows / 3) |tile| {
        const visible: u32 = @intCast(first + tile * 3 + 2);
        try Run.go(try attentionScoresTiled(storage, caps, 3), caps, .{ (visible + score_rows - 1) / score_rows, q.kv_heads, 1 },
            &.{ bytes(Memory.queries[tile * 3 * attention ..]), bytes(&Memory.kv), bytes(&Memory.row_scores) }, &.{ stride, visible - 1, 0 }, &trap);
        for (0..3) |token| {
            const row = tile * 3 + token;
            const count: u32 = @intCast(first + row);
            const row_scores = bytes(Memory.row_scores[token * q.attention_heads * stride ..]);
            try Run.go(try attentionSoftmaxWide(storage, caps), caps, .{ q.attention_heads, 1, 1 }, &.{row_scores}, &.{ stride, count - 1, 0 }, &trap);
            const tiles = (count + value_chunk - 1) / value_chunk;
            try Run.go(try valuePartials(storage, caps), caps, .{ q.attention_heads, tiles, 1 }, &.{ bytes(&Memory.kv), row_scores, bytes(&Memory.partials) }, &.{ stride, count }, &trap);
            try Run.go(try reduceValues(storage, caps), caps, .{ q.attention_heads, 1, 1 },
                &.{ bytes(&Memory.partials), bytes(Memory.qkv[row * qkv_width ..]), bytes(Memory.expected[row * attention ..]) }, &.{tiles}, &trap);
        }
    }
    const last: u32 = first + rows - 1;
    try Run.go(try attentionScorePanels(storage, caps), caps, .{ (last + score_panel_keys - 1) / score_panel_keys, q.kv_heads, rows },
        &.{ bytes(&Memory.queries), bytes(&Memory.kv), bytes(&Memory.scores) }, &.{ stride, last - 1, panel_stride }, &trap);
    try Run.go(try attentionSoftmaxPanels(storage, caps), caps, .{ q.attention_heads, rows, 1 }, &.{bytes(&Memory.scores)}, &.{ panel_stride, first - 1, 0 }, &trap);
    try Run.go(try attentionValuePanels(storage, caps), caps, .{ q.kv_heads, rows, value_planes },
        &.{ bytes(&Memory.kv), bytes(&Memory.scores), bytes(&Memory.qkv), bytes(&Memory.actual) }, &.{ stride, first, qkv_width * 4, panel_stride }, &trap);
    try std.testing.expectEqualSlices(u32, @ptrCast(&Memory.expected), @ptrCast(&Memory.actual));
}

test "expanded KV prefix mirrors quantized rows bit for bit" {
    const width = 2 * q.kv_heads * q.head_size;
    const mirror_rows = 5;
    const destination_row = 2;
    const sentinel: f32 = 123;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var bytes: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var input: [width]f32 = undefined;
    for (&input, 0..) |*value, i| {
        const n: i32 = @intCast((i * 61 + i / 8) % 511);
        value.* = @as(f32, @floatFromInt(n - 255)) / 51.75;
    }
    @memset(input[32..64], 0);
    var quantized: [width]i8 = undefined;
    var scales: [width / 32]f32 = undefined;
    var expected_q: [width]i8 = undefined;
    var expected_d: [width / 32]f32 = undefined;
    var mirror: [2 * q.kv_heads][mirror_rows][q.head_size]f32 = @splat(@splat(@splat(sentinel)));
    const caps = gpu.interp_caps;
    var trap: gpu.interp.Trap = .{};
    var work = gpu.Work.init(&Memory.bytes);
    const standard = try k.q80Quant(storage, caps);
    const groups = k.q80Groups(width, 1);
    _ = try gpu.interp.runKernel(&standard, caps, groups, &.{
        std.mem.asBytes(&input), std.mem.asBytes(&expected_q), std.mem.asBytes(&expected_d),
    }, &.{ width, width / 32, 0 }, &work, &trap);
    const expanded = try k.q80QuantWithMirror(storage, caps, q.head_size);
    work = gpu.Work.init(&Memory.bytes);
    _ = try gpu.interp.runKernel(&expanded, caps, groups, &.{
        std.mem.asBytes(&input), std.mem.asBytes(&quantized), std.mem.asBytes(&scales), std.mem.asBytes(&mirror),
    }, &.{ width, width / 32, 0, mirror_rows, destination_row }, &work, &trap);
    try std.testing.expectEqualSlices(i8, &expected_q, &quantized);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected_d), std.mem.asBytes(&scales));
    for (mirror, 0..) |plane, p| for (plane, 0..) |values, row| {
        for (values, 0..) |value, channel| {
            const i = p * q.head_size + channel;
            const expected = if (row == destination_row)
                @as(f32, @floatFromInt(expected_q[i])) * expected_d[i / 32]
            else
                sentinel;
            try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(value)));
        }
    };
}

test "tiered KV gather preserves quantized rows at the tier boundary" {
    const rows = 7;
    const hot = 3;
    const planes = 2 * q.kv_heads;
    const row_bytes = planes * q.head_size;
    const scales_per_row = row_bytes / 32;
    const Memory = struct {
        var instructions: [1024]kir.Inst = undefined;
        var types: [1024]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var keys: [rows * row_bytes]i8 align(16) = undefined;
        var scales: [rows * scales_per_row]f32 align(16) = undefined;
        var expected: [rows * row_bytes]f32 align(16) = undefined;
        var actual: [rows * row_bytes]f32 align(16) = undefined;
    };
    for (&Memory.keys, 0..) |*x, i| x.* = @bitCast(@as(u8, @truncate(i * 11 + i / row_bytes)));
    for (&Memory.scales, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i % 31 + 1)) / 128;
    var unused: [1]u32 = .{0};
    const caps = gpu.interp_caps;
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var work = gpu.Work.init(&Memory.work);
    var trap: gpu.interp.Trap = .{};
    const groups = .{ (rows + gatherRows(caps) - 1) / gatherRows(caps), planes, 1 };
    const single = try gatherKV(storage, caps);
    _ = try gpu.interp.runKernel(&single, caps, groups, &.{
        std.mem.asBytes(&Memory.keys), std.mem.asBytes(&Memory.scales), std.mem.asBytes(&unused), std.mem.asBytes(&Memory.expected),
    }, &.{0, 0, rows, rows}, &work, &trap);
    work = gpu.Work.init(&Memory.work);
    const tiered = try gatherTieredKV(storage, caps);
    _ = try gpu.interp.runKernel(&tiered, caps, groups, &.{
        std.mem.sliceAsBytes(Memory.keys[0 .. hot * row_bytes]),
        std.mem.sliceAsBytes(Memory.scales[0 .. hot * scales_per_row]),
        std.mem.asBytes(&unused),
        std.mem.asBytes(&Memory.actual),
        std.mem.sliceAsBytes(Memory.keys[hot * row_bytes ..]),
        std.mem.sliceAsBytes(Memory.scales[hot * scales_per_row ..]),
    }, &.{0, 0, rows, rows, hot}, &work, &trap);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&Memory.expected), std.mem.asBytes(&Memory.actual));
    for (0..rows) |row| for (0..planes) |plane| for (0..q.head_size) |channel| {
        const src = row * row_bytes + plane * q.head_size + channel;
        const dst = (plane * rows + row) * q.head_size + channel;
        const expected = @as(f32, @floatFromInt(Memory.keys[src])) * Memory.scales[src / 32];
        try std.testing.expectEqual(expected, Memory.actual[dst]);
    };
}

test "packed index scoring handles a partial workgroup" {
    const rows = 7;
    const Memory = struct {
        var instructions: [1024]kir.Inst = undefined;
        var types: [1024]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var queries: [q.indexer_heads * q.indexer_width]f32 = undefined;
        var keys: [rows * q.indexer_width]f32 = undefined;
        var scores: [rows]f32 = undefined;
    };
    for (&Memory.queries, 0..) |*x, i| x.* = @floatFromInt(@as(i32, @intCast(i % 13)) - 6);
    for (&Memory.keys, 0..) |*x, i| x.* = @floatFromInt(@as(i32, @intCast(i % 7)) - 3);
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const kernel = try indexScores(.{ .insts = &Memory.instructions, .tys = &Memory.types }, caps);
    var work = gpu.Work.init(&Memory.work);
    var trap: gpu.interp.Trap = .{};
    const tile = indexScoreRows(caps);
    _ = try gpu.interp.runKernel(&kernel, caps, .{ (rows + tile - 1) / tile, 1, 1 }, &.{
        std.mem.asBytes(&Memory.queries), std.mem.asBytes(&Memory.keys), std.mem.asBytes(&Memory.scores),
    }, &.{rows}, &work, &trap);
    for (0..rows) |row| {
        var expected: f32 = 0;
        for (0..q.indexer_heads) |head| {
            var dot: f32 = 0;
            const query = Memory.queries[head * q.indexer_width ..][0..q.indexer_width];
            const key = Memory.keys[row * q.indexer_width ..][0..q.indexer_width];
            for (query, key) |x, y| dot += x * y;
            expected += @max(0, dot);
        }
        try std.testing.expectEqual(expected * (1.0 / @sqrt(@as(f32, q.indexer_width))), Memory.scores[row]);
    }
}

test "what a word looks back at is the mean of the heads" {
    const Memory = struct {
        var instructions: [1024]kir.Inst = undefined;
        var types: [1024]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
        var scores: [q.attention_heads][selected_capacity]f32 align(16) = undefined;
        var pools: [selected_pools]u32 align(16) = undefined;
        var out: [seen_words]u32 align(16) = undefined;
    };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const kernel = try attentionSeen(.{ .insts = &Memory.instructions, .tys = &Memory.types }, caps);
    for (&Memory.scores, 0..) |*head, h| for (head, 0..) |*x, i| {
        x.* = @floatFromInt(h * 2 + i);
    };
    for (&Memory.pools, 0..) |*x, i| x.* = @intCast(i * 3);
    for ([_]struct { u32, u32 }{ .{ 45, 0 }, .{ q.indexer_top_k + 1, 1 } }) |one| {
        const rows, const sparse = one;
        @memset(&Memory.out, 0xffffffff);
        var work = gpu.Work.init(&Memory.scratch);
        var trap: gpu.interp.Trap = .{};
        _ = try gpu.interp.runKernel(&kernel, caps, .{ (rows + 31) / 32, 1, 1 }, &.{ std.mem.asBytes(&Memory.scores), std.mem.asBytes(&Memory.pools), std.mem.asBytes(&Memory.out) }, &.{ selected_capacity, rows, sparse }, &work, &trap);
        for (Memory.out[0..rows], 0..) |x, i| try std.testing.expectEqual(@as(f32, @floatFromInt(q.attention_heads - 1 + i)), @as(f32, @bitCast(x)));
        try std.testing.expectEqual(0xffffffff, Memory.out[rows]);
        for (Memory.out[seen_pools_at..], 0..) |x, i| try std.testing.expectEqual(if (sparse != 0) @as(u32, @intCast(i * 3)) else 0xffffffff, x);
    }
}

test "wide softmax keeps causal padding and the original stripe sum" {
    const rows = 1301;
    const stride = 2051;
    const heads = 2;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var scores: [heads * stride]f32 = undefined;
        var expected: [heads * stride]f32 = undefined;
    };
    @memset(&Memory.scores, -30000);
    for (0..heads) |head| {
        for (Memory.scores[head * stride ..][0..rows], 0..) |*score, i| {
            score.* = if (head == 0) @as(f32, @floatFromInt(@as(i32, @intCast(i % 37)) - 18)) * 0.125 else 0;
        }
    }
    Memory.expected = Memory.scores;
    for (0..heads) |head| {
        const values = Memory.expected[head * stride ..][0..rows];
        var maximum: f32 = -std.math.inf(f32);
        for (values) |score| maximum = @max(maximum, score);
        var sums: [64]f32 = @splat(0);
        for (values, 0..) |*score, i| {
            score.* = @exp(score.* - maximum);
            sums[i % 64] += score.*;
        }
        var span: usize = 1;
        while (span < sums.len) : (span *= 2) {
            var i: usize = 0;
            while (i < sums.len) : (i += span * 2) sums[i] += sums[i + span];
        }
        const inverse: f32 = 1 / sums[0];
        for (values) |*score| score.* *= inverse;
    }
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const kernel = try attentionSoftmaxWide(.{ .insts = &Memory.instructions, .tys = &Memory.types }, caps);
    var work = gpu.Work.init(&Memory.work);
    var trap: gpu.interp.Trap = .{};
    _ = try gpu.interp.runKernel(&kernel, caps, .{heads, 1, 1}, &.{
        std.mem.asBytes(&Memory.scores),
    }, &.{stride, rows - 1, 0}, &work, &trap);
    for (0..heads) |head| {
        for (Memory.expected[head * stride ..][0..rows], Memory.scores[head * stride ..][0..rows]) |expected, actual| {
            try std.testing.expectApproxEqAbs(expected, actual, 0.00000001);
        }
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(Memory.expected[head * stride + rows ..][0 .. stride - rows]), std.mem.sliceAsBytes(Memory.scores[head * stride + rows ..][0 .. stride - rows]));
    }
}

test "tiled attention maps partial warp tiles and grouped heads correctly" {
    const stride = 7;
    const rows = 5;
    const tokens = 3;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var queries: [tokens * q.attention_heads * q.head_size]f32 = undefined;
        var keys: [q.kv_heads * stride * q.head_size]f32 = undefined;
        var scores: [tokens * q.attention_heads * stride]f32 = undefined;
    };
    for (&Memory.queries, 0..) |*x, i| x.* = @floatFromInt(@as(i32, @intCast((i * 31) % 53)) - 26);
    for (&Memory.keys, 0..) |*x, i| x.* = @floatFromInt(@as(i32, @intCast((i * 59) % 71)) - 35);
    @memset(&Memory.scores, -40000);
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const kernel = try attentionScoresTiled(.{ .insts = &Memory.instructions, .tys = &Memory.types }, caps, tokens);
    var work = gpu.Work.init(&Memory.work);
    var trap: gpu.interp.Trap = .{};
    _ = try gpu.interp.runKernel(&kernel, caps, .{ (rows + score_rows - 1) / score_rows, q.kv_heads, 1 }, &.{
        std.mem.asBytes(&Memory.queries), std.mem.asBytes(&Memory.keys), std.mem.asBytes(&Memory.scores),
    }, &.{stride, rows - 1, 0}, &work, &trap);
    for (0..tokens * q.attention_heads) |head| {
        const query = Memory.queries[head * q.head_size ..][0..q.head_size];
        const key_head = (head % q.attention_heads) / (q.attention_heads / q.kv_heads);
        for (0..stride) |row| {
            var expected: f32 = -40000;
            if (row < rows) {
                const key = Memory.keys[(key_head * stride + row) * q.head_size ..][0..q.head_size];
                var dot: f32 = 0;
                for (query, key) |x, y| dot += x * y;
                expected = dot * 0.0625;
            }
            try std.testing.expectEqual(expected, Memory.scores[head * stride + row]);
        }
    }
}

test "QSA keeps the global top pools across partially filled pages" {
    const pool_count = 2300;
    const pages = (pool_count + sort_page - 1) / sort_page;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var memory: [8 << 20]u8 align(64) = undefined;
        var scores: [pool_count]f32 = undefined;
        var a: [pages * selected_pools * 2]u32 = undefined;
        var b: [pages * selected_pools * 2]u32 = undefined;
        var selected: [selected_pools]u32 = undefined;
    };
    for (&Memory.scores, 0..) |*score, i| score.* = @floatFromInt(i / 2);
    const storage = kir.Storage{ .insts = &Memory.instructions, .tys = &Memory.types };
    const caps = gpu.interp_caps;
    var work = gpu.Work.init(&Memory.memory);
    var trap: gpu.interp.Trap = .{};
    const a = std.mem.asBytes(&Memory.a);
    const b = std.mem.asBytes(&Memory.b);
    const select = try selectPages(storage, caps);
    _ = try gpu.interp.runKernel(&select, caps, .{ pages, 1, 1 }, &.{ std.mem.asBytes(&Memory.scores), a }, &.{pool_count}, &work, &trap);
    const merge = try mergePages(storage, caps);
    _ = try gpu.interp.runKernel(&merge, caps, .{ 2, 1, 1 }, &.{ a, b }, &.{pages}, &work, &trap);
    _ = try gpu.interp.runKernel(&merge, caps, .{ 1, 1, 1 }, &.{ b, a }, &.{2}, &work, &trap);
    const order = try orderSelected(storage, caps);
    _ = try gpu.interp.runKernel(&order, caps, .{ 1, 1, 1 }, &.{ a, std.mem.asBytes(&Memory.selected) }, &.{}, &work, &trap);
    for (Memory.selected, 0..) |id, i| try std.testing.expectEqual(@as(u32, @intCast(pool_count - selected_pools + i)), id);
}
