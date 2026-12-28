//! Q4NX, the files that FastFlowLM runs on the neural processor of AMD's Ryzen
//! AI (XDNA2). A model.q4nx is a safetensors file in which every matrix is cut
//! into tiles of 32 rows and 256 columns, 5,120 bytes each:
//!
//!   8 x 32  bf16  the step of 32 columns of a row; rows run fastest
//!   8 x 32  bf16  the least value, in the same order
//!   256 x 16      4 bit codes column by column, the even row in the low half
//!
//! weight = step * code + least. Matrices narrower than whole tiles end in
//! zeros. The embedding table and the norms are bf16.
//!
//! Read off AMD's own converter, https://github.com/ROCm/FLM_Q4NX_Converter
//! (Apache-2.0): q4nx/model_converter.py `_pack_q4nx`, q4nx/models/*.py and
//! configs/*.json, and held against the headers of the files that FastFlowLM
//! publishes (Llama-3.2-1B, Qwen3-0.6B, Qwen2.5-3B, LFM2-1.2B). Families whose
//! matrices are turned around further (Gemma, Qwen3.5, GPT-OSS, pictures) are
//! left out.
const std = @import("std");
const quantize = @import("quantize.sig");
const Type = quantize.Type;

pub const rows = 32;
pub const cols = 256;
pub const group = 32;
const groups = cols / group;
pub const tile_bytes = 4 * groups * rows + cols * rows / 2;

pub const Family = enum {
    llama,
    qwen2,
    qwen3,
    lfm2,

    /// By `general.architecture` of a GGUF.
    pub fn of(arch: []const u8) ?Family {
        return std.meta.stringToEnum(Family, arch);
    }
    /// Codes are -8 to 7 and the least value is 0, as in Q4_0; else 0 to 15,
    /// as in Q4_1. A head made of the embedding table is Q4_1 in LFM2.
    pub fn signed(f: Family, tied_head: bool) bool {
        return switch (f) {
            .llama, .qwen3 => false,
            .qwen2 => true,
            .lfm2 => !tied_head,
        };
    }
    pub fn table(f: Family) []const u8 {
        return if (f == .lfm2) "model.token_embd.weight" else "model.embed_tokens.weight";
    }
    /// The matrices between the layers' two halves have whole pieces of 512
    /// rows, or columns, in Qwen2.
    pub fn padded(f: Family, from: []const u8, shape: [2]u64) [2]u64 {
        var out = shape;
        if (f == .qwen2) {
            const end = tail(from);
            if (std.mem.eql(u8, end, "ffn_down.weight")) out[1] = std.mem.alignForward(u64, out[1], 512);
            if (std.mem.eql(u8, end, "ffn_up.weight") or std.mem.eql(u8, end, "ffn_gate.weight")) out[0] = std.mem.alignForward(u64, out[0], 512);
        }
        return out;
    }
    /// The name of a GGUF's tensor in the new file; null: not one of these.
    pub fn name(f: Family, from: []const u8, out: []u8) ?[]const u8 {
        const whole = [_][2][]const u8{
            .{ "output.weight", "lm_head.weight" },
            .{ if (f == .lfm2) "token_embd_norm.weight" else "output_norm.weight", "model.norm.weight" },
            .{ "rope_freqs.weight", "rope_freqs.weight" },
        };
        if (std.mem.eql(u8, from, "token_embd.weight")) return f.table();
        for (whole, 0..) |w, i| if (std.mem.eql(u8, from, w[0])) return if (i == 2 and f != .llama) null else w[1];
        const end = tail(from);
        if (end.len == from.len) return null;
        const layer = from["blk.".len .. from.len - end.len - 1];
        for (parts) |p| if (std.mem.eql(u8, end, p[0])) {
            if (std.mem.endsWith(u8, end, ".bias") != (f == .qwen2 and std.mem.endsWith(u8, end, ".bias"))) return null;
            if (std.mem.startsWith(u8, end, "shortconv.") and f != .lfm2) return null;
            if (std.mem.endsWith(u8, p[0], "_q_norm.weight") or std.mem.endsWith(u8, p[0], "_k_norm.weight")) if (f != .qwen3 and f != .lfm2) return null;
            return std.fmt.bufPrint(out, "model.layers.{s}.{s}", .{ layer, p[1] }) catch null;
        };
        return null;
    }
    fn tail(from: []const u8) []const u8 {
        if (!std.mem.startsWith(u8, from, "blk.")) return from;
        const dot = std.mem.indexOfScalarPos(u8, from, 4, '.') orelse return from;
        return from[dot + 1 ..];
    }
    /// GGUF holds the rows of these in another order (`Swap`).
    pub fn swaps(f: Family, from: []const u8) bool {
        const end = tail(from);
        return f == .llama and (std.mem.eql(u8, end, "attn_q.weight") or std.mem.eql(u8, end, "attn_k.weight"));
    }
};
const parts = [_][2][]const u8{
    .{ "attn_q.weight", "self_attn.q_proj.weight" },
    .{ "attn_k.weight", "self_attn.k_proj.weight" },
    .{ "attn_v.weight", "self_attn.v_proj.weight" },
    .{ "attn_output.weight", "self_attn.o_proj.weight" },
    .{ "attn_q.bias", "self_attn.q_proj.bias" },
    .{ "attn_k.bias", "self_attn.k_proj.bias" },
    .{ "attn_v.bias", "self_attn.v_proj.bias" },
    .{ "attn_q_norm.weight", "self_attn.q_norm.weight" },
    .{ "attn_k_norm.weight", "self_attn.k_norm.weight" },
    .{ "ffn_up.weight", "mlp.up_proj.weight" },
    .{ "ffn_gate.weight", "mlp.gate_proj.weight" },
    .{ "ffn_down.weight", "mlp.down_proj.weight" },
    .{ "shortconv.in_proj.weight", "shortconv.in_proj.weight" },
    .{ "shortconv.out_proj.weight", "shortconv.out_proj.weight" },
    .{ "shortconv.conv.weight", "shortconv.conv.weight" },
    .{ "attn_norm.weight", "input_layernorm.weight" },
    .{ "ffn_norm.weight", "post_attention_layernorm.weight" },
};

/// The row of a GGUF in which row `r` of the new file lies, for heads of
/// `head` rows: there the two halves of a head are mixed row by row.
pub fn swapped(r: u64, head: u64) u64 {
    const in = r % head;
    return r - in + (in % (head / 2)) * 2 + in / (head / 2);
}

/// 32 weights of a row: weight = step * code + least.
const Group = struct { step: u16 = 0, least: u16 = 0, codes: [group]u4 = @splat(0) };

fn brainBelow(v: f32) u16 {
    const cut = quantize.toBrain(v);
    if (quantize.fromBrain(cut) <= v) return cut;
    return if (cut & 0x8000 != 0) cut + 1 else if (cut == 0) 0x8001 else cut - 1;
}
fn brainAbove(v: f32) u16 {
    const cut = quantize.toBrain(v);
    return if (quantize.fromBrain(cut) >= v) cut else cut + 1;
}

/// Rounds 32 weights.
fn round(x: *const [group]f32, signed: bool) quantize.Error!Group {
    var g = Group{};
    var low: f32 = x[0];
    var high: f32 = x[0];
    var most: f32 = 0;
    for (x) |v| {
        if (!std.math.isFinite(v)) return error.NonFiniteWeight;
        low = @min(low, v);
        high = @max(high, v);
        if (@abs(v) > @abs(most)) most = v;
    }
    if (signed) {
        g.step = quantize.toBrain(most / -8);
        const step = quantize.fromBrain(g.step);
        if (step == 0) return .{};
        for (&g.codes, x) |*c, v| c.* = @bitCast(@as(i4, @intFromFloat(std.math.clamp(@round(v / step), -8, 7))));
        return g;
    }
    // Both are rounded outwards, so that no weight falls off an end.
    g.least = brainBelow(low);
    const least = quantize.fromBrain(g.least);
    g.step = brainAbove((high - least) / 15);
    const step = quantize.fromBrain(g.step);
    if (!std.math.isFinite(least) or !std.math.isFinite(step)) return error.NonFiniteWeight;
    if (step == 0) return g;
    for (&g.codes, x) |*c, v| c.* = @intFromFloat(std.math.clamp(@round((v - least) / step), 0, 15));
    return g;
}
/// The group as a block of Q4_0 or Q4_1 has it, not rounded again but for the
/// step, which is bf16 here.
fn take(t: Type, block: []const u8, signed: bool) ?Group {
    var g = Group{};
    if (t != .q4_0 and (t != .q4_1 or signed)) return null;
    const step = quantize.fromHalf(std.mem.readInt(u16, block[0..2], .little));
    g.step = quantize.toBrain(step);
    const codes = block[if (t == .q4_0) 2 else 4..];
    if (t == .q4_1) {
        g.least = quantize.toBrain(quantize.fromHalf(std.mem.readInt(u16, block[2..4], .little)));
    } else if (!signed) g.least = quantize.toBrain(-8 * quantize.fromBrain(g.step));
    for (0..group / 2) |i| {
        g.codes[i] = @truncate(codes[i]);
        g.codes[i + group / 2] = @truncate(codes[i] >> 4);
    }
    // (0 to 15 around 8, in two's complement around 0)
    if (signed) for (&g.codes) |*c| {
        c.* ^= 8;
    };
    return g;
}

/// Puts one group of a row into its tile.
fn put(tile: *[tile_bytes]u8, row: usize, column_group: usize, g: *const Group) void {
    const at = 2 * (column_group * rows + row);
    std.mem.writeInt(u16, tile[at..][0..2], g.step, .little);
    std.mem.writeInt(u16, tile[2 * groups * rows + at ..][0..2], g.least, .little);
    for (g.codes, 0..) |c, i| {
        const place = &tile[4 * groups * rows + (column_group * group + i) * (rows / 2) + row / 2];
        place.* = if (row % 2 == 0) (place.* & 0xf0) | c else (place.* & 0x0f) | (@as(u8, c) << 4);
    }
}

/// One row of a matrix into its row of tiles, which begins as zeros. `bytes`
/// is the row as the source has it and `x` what it stands for.
pub fn packRow(tiles: []u8, row: usize, t: Type, bytes: []const u8, x: []const f32, signed: bool) quantize.Error!void {
    if (x.len % group != 0) return error.RowNotWholeBlocks;
    for (0..x.len / group) |i| {
        const have = if (t == .q4_0 or t == .q4_1) take(t, bytes[i * t.blockBytes() ..][0..t.blockBytes()], signed) else null;
        const g = have orelse try round(x[i * group ..][0..group], signed);
        put(tiles[i / groups * tile_bytes ..][0..tile_bytes], row, i % groups, &g);
    }
}
/// The reader: one row back out of its row of tiles, and the widest step in it.
pub fn unpackRow(tiles: []const u8, row: usize, signed: bool, out: []f32) f32 {
    var widest: f32 = 0;
    for (out, 0..) |*o, c| {
        const tile = tiles[c / cols * tile_bytes ..][0..tile_bytes];
        const in = c % cols;
        const at = 2 * (in / group * rows + row);
        const step = quantize.fromBrain(std.mem.readInt(u16, tile[at..][0..2], .little));
        const least = quantize.fromBrain(std.mem.readInt(u16, tile[2 * groups * rows + at ..][0..2], .little));
        const both = tile[4 * groups * rows + in * (rows / 2) + row / 2];
        const code: u4 = @truncate(if (row % 2 == 0) both else both >> 4);
        const n: f32 = if (signed) @floatFromInt(@as(i4, @bitCast(code))) else @floatFromInt(code);
        o.* = step * n + least;
        widest = @max(widest, @abs(step));
    }
    return widest;
}
/// Whether a row that was read back is the one that was packed: half a step
/// off, a whole one at the short end of the codes from -8 to 7.
pub fn close(x: []const f32, back: []const f32, widest: f32) bool {
    for (x, back) |a, b| if (!(@abs(a - b) <= 1.1 * widest + 1e-30)) return false;
    return true;
}
/// Rows of tiles are whole: bytes of a matrix.
pub fn matrixBytes(shape: [2]u64) u64 {
    return shape[0] / rows * ((shape[1] + cols - 1) / cols) * tile_bytes;
}

test "q4nx: where step, least value and codes lie" {
    // What `_pack_q4nx` of the converter makes of row 3, column 33: group 1.
    var tile: [tile_bytes]u8 = @splat(0);
    var g = Group{ .step = 0x3f80, .least = 0xbf80 };
    g.codes[1] = 9;
    put(&tile, 3, 1, &g);
    try std.testing.expectEqual(5120, tile_bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x3f }, tile[2 * (32 + 3) ..][0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0xbf }, tile[512 + 2 * (32 + 3) ..][0..2]);
    try std.testing.expectEqual(0x90, tile[1024 + 33 * 16 + 1]);
    var out: [64]f32 = undefined;
    try std.testing.expectEqual(1, unpackRow(&tile, 3, false, &out));
    try std.testing.expect(out[33] == 8 and out[32] == -1 and out[31] == 0);
}
test "q4nx: a row there and back from every type" {
    var x: [320]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 1.7) * 0.3 + 0.05;
    for ([_]Type{ .f32, .bf16, .q8_0, .q4_0, .q4_1 }) |t| for ([_]bool{ false, true }) |signed| {
        var bytes: [320 * 4]u8 = undefined;
        const n: usize = @intCast(try t.rowBytes(x.len));
        try quantize.encodeRow(t, &x, bytes[0..n], null, null);
        var here: [320]f32 = undefined;
        try quantize.decodeRow(t, bytes[0..n], &here);
        var tiles: [2 * tile_bytes]u8 = @splat(0);
        for ([_]usize{ 0, 31 }) |row| {
            try packRow(&tiles, row, t, bytes[0..n], &here, signed);
            var back: [320]f32 = undefined;
            const widest = unpackRow(&tiles, row, signed, &back);
            try std.testing.expect(close(&here, &back, widest));
            // Nothing is rounded again: only the step has fewer digits.
            if (t == .q4_0 or (t == .q4_1 and !signed)) for (here, back) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.08 * widest);
        }
        // What lies behind the end of the row stays zero.
        try std.testing.expect(std.mem.allEqual(u8, tiles[tile_bytes + 4 * groups * rows + 64 * 16 ..], 0));
    };
}
test "q4nx: names, and the rows of a head" {
    var room: [96]u8 = undefined;
    try std.testing.expectEqualStrings("model.layers.12.self_attn.o_proj.weight", Family.llama.name("blk.12.attn_output.weight", &room).?);
    try std.testing.expectEqualStrings("model.token_embd.weight", Family.lfm2.name("token_embd.weight", &room).?);
    try std.testing.expect(Family.llama.name("blk.0.attn_q.bias", &room) == null and Family.qwen2.name("blk.0.attn_q.bias", &room) != null);
    try std.testing.expect(Family.qwen3.name("blk.0.ffn_gate_exps.weight", &room) == null and Family.of("gemma3") == null);
    // (g p q) becomes (g q p): rows 0 and 1 of a GGUF are the first of each half.
    try std.testing.expect(swapped(0, 64) == 0 and swapped(1, 64) == 2 and swapped(32, 64) == 1 and swapped(64 + 33, 64) == 64 + 3);
    try std.testing.expectEqual([2]u64{ 5120, 896 }, Family.qwen2.padded("blk.0.ffn_up.weight", .{ 4864, 896 }));
}
