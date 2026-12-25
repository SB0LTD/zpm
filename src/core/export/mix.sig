//! Which type each tensor of a model gets for a named quality ("Q4_K_M"):
//! small tensors and norms stay in full precision, the output layer and the
//! value projections get more bits than the rest.
//!
//! The rules are those of llama.cpp's quantizer (src/llama-quant.cpp, MIT
//! License, Copyright (c) 2023-2026 The ggml authors; the licence text is in
//! quantize.sig), so a file made here has the types users know by that name.
//! Tensors must be asked for in file order: by layer, then by name.
const std = @import("std");
const quantize = @import("quantize.sig");
const Type = quantize.Type;

pub const Quality = enum {
    f32,
    bf16,
    f16,
    q8_0,
    q6_k,
    q5_k_m,
    q5_k_s,
    q5_1,
    q5_0,
    q4_k_m,
    q4_k_s,
    q4_1,
    q4_0,
    iq4_xs,
    iq4_nl,
    q3_k_l,
    q3_k_m,
    q3_k_s,
    iq3_m,
    iq3_s,
    iq3_xs,
    iq3_xxs,
    q2_k_l,
    q2_k,
    q2_k_s,
    iq2_m,
    iq2_s,
    iq2_xs,
    iq2_xxs,

    pub fn label(q: Quality) []const u8 {
        return table[@backingInt(q)].label;
    }
    /// The number a GGUF file stores as `general.file_type`.
    pub fn fileType(q: Quality) u32 {
        return table[@backingInt(q)].file_type;
    }
    pub fn base(q: Quality) Type {
        return table[@backingInt(q)].base;
    }
    /// Average bits per weight, for a size estimate before the export.
    pub fn bits(q: Quality) f32 {
        return table[@backingInt(q)].bits;
    }
    /// Uses 2 bit types that give unusable files without an importance matrix.
    pub fn needsImportance(q: Quality) bool {
        return switch (q) {
            .iq2_m, .iq2_s, .iq2_xs, .iq2_xxs, .iq3_xxs, .iq3_xs, .q2_k_s => true,
            else => false,
        };
    }
    pub fn fromLabel(text: []const u8) ?Quality {
        for (table, 0..) |row, i| if (std.ascii.eqlIgnoreCase(row.label, text)) return @fromBackingInt(@intCast(i));
        return null;
    }
};

const Row = struct { label: []const u8, file_type: u32, base: Type, bits: f32 };
const table = [_]Row{
    .{ .label = "F32", .file_type = 0, .base = .f32, .bits = 32 },
    .{ .label = "BF16", .file_type = 32, .base = .bf16, .bits = 16 },
    .{ .label = "F16", .file_type = 1, .base = .f16, .bits = 16 },
    .{ .label = "Q8_0", .file_type = 7, .base = .q8_0, .bits = 8.5 },
    .{ .label = "Q6_K", .file_type = 18, .base = .q6_k, .bits = 6.56 },
    .{ .label = "Q5_K_M", .file_type = 17, .base = .q5_k, .bits = 5.67 },
    .{ .label = "Q5_K_S", .file_type = 16, .base = .q5_k, .bits = 5.57 },
    .{ .label = "Q5_1", .file_type = 9, .base = .q5_1, .bits = 6 },
    .{ .label = "Q5_0", .file_type = 8, .base = .q5_0, .bits = 5.5 },
    .{ .label = "Q4_K_M", .file_type = 15, .base = .q4_k, .bits = 4.83 },
    .{ .label = "Q4_K_S", .file_type = 14, .base = .q4_k, .bits = 4.6 },
    .{ .label = "Q4_1", .file_type = 3, .base = .q4_1, .bits = 5 },
    .{ .label = "Q4_0", .file_type = 2, .base = .q4_0, .bits = 4.5 },
    .{ .label = "IQ4_XS", .file_type = 30, .base = .iq4_xs, .bits = 4.25 },
    .{ .label = "IQ4_NL", .file_type = 25, .base = .iq4_nl, .bits = 4.5 },
    .{ .label = "Q3_K_L", .file_type = 13, .base = .q3_k, .bits = 4.27 },
    .{ .label = "Q3_K_M", .file_type = 12, .base = .q3_k, .bits = 3.91 },
    .{ .label = "Q3_K_S", .file_type = 11, .base = .q3_k, .bits = 3.5 },
    .{ .label = "IQ3_M", .file_type = 27, .base = .iq3_s, .bits = 3.7 },
    .{ .label = "IQ3_S", .file_type = 26, .base = .iq3_s, .bits = 3.44 },
    .{ .label = "IQ3_XS", .file_type = 22, .base = .iq3_s, .bits = 3.3 },
    .{ .label = "IQ3_XXS", .file_type = 23, .base = .iq3_xxs, .bits = 3.06 },
    .{ .label = "Q2_K_L", .file_type = 10, .base = .q2_k, .bits = 3.35 },
    .{ .label = "Q2_K", .file_type = 10, .base = .q2_k, .bits = 2.96 },
    .{ .label = "Q2_K_S", .file_type = 21, .base = .q2_k, .bits = 2.7 },
    .{ .label = "IQ2_M", .file_type = 29, .base = .iq2_s, .bits = 2.7 },
    .{ .label = "IQ2_S", .file_type = 28, .base = .iq2_xs, .bits = 2.5 },
    .{ .label = "IQ2_XS", .file_type = 20, .base = .iq2_xs, .bits = 2.31 },
    .{ .label = "IQ2_XXS", .file_type = 19, .base = .iq2_xxs, .bits = 2.06 },
};
comptime {
    if (table.len != std.enums.values(Quality).len) @compileError("one row per quality");
}

/// Known names this code does not write, with the reason to show.
pub const Missing = struct { label: []const u8, reason: []const u8 };
pub const unavailable = [_]Missing{
    .{ .label = "IQ1_S", .reason = "The 1 bit types are not implemented." },
    .{ .label = "IQ1_M", .reason = "The 1 bit types are not implemented." },
    .{ .label = "TQ1_0", .reason = "Ternary types only suit models trained for them." },
    .{ .label = "TQ2_0", .reason = "Ternary types only suit models trained for them." },
    .{ .label = "Q1_0", .reason = "This type only suits models trained for it." },
    .{ .label = "Q2_0", .reason = "This type only suits models trained for it." },
    .{ .label = "MXFP4_MOE", .reason = "The MXFP4 types are not implemented." },
};

pub const Model = struct {
    blocks: u32,
    heads: u32 = 0,
    kv_heads: u32 = 0,
    experts: u32 = 0,
    /// The token table is also the output layer.
    tied: bool = true,
    /// Tensors in the file that count as value projections.
    value_tensors: u32 = 0,
};

fn has(name: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, name, part) != null;
}

/// Numbers that are read as they are, never through a matrix product.
pub fn staysFull(name: []const u8, dims: usize) bool {
    if (dims <= 1 or std.mem.endsWith(u8, name, "_norm.weight")) return true;
    if (!std.mem.endsWith(u8, name, ".weight") and !std.mem.endsWith(u8, name, ".lora_a") and !std.mem.endsWith(u8, name, ".lora_b")) return true;
    for ([_][]const u8{ ".ffn_gate_inp.weight", ".ffn_gate_inp_shexp.weight", ".ssm_conv1d.weight", ".shortconv.conv.weight", ".indexer.proj.weight" }) |s| {
        if (std.mem.endsWith(u8, name, s)) return true;
    }
    return false;
}

/// Whether a quality may change this tensor's type at all. `dims` counts
/// sizes up to the last one above 1: a single row stays as it is.
pub fn mayQuantize(name: []const u8, dims: usize) bool {
    if (dims < 2 or !std.mem.endsWith(u8, name, "weight")) return false;
    for ([_][]const u8{
        "_norm.weight",          "ffn_gate_inp.weight",   "ssm_conv1d",              "shortconv.conv.weight",
        "indexer.k_proj.weight", "indexer.q_proj.weight", "ffn_gate_tid2eid.weight", "altup",
        "laurel",                "per_layer_model_proj",  "attn_rel_b.weight",       ".position_embd",
        ".patch_embd",           "conv2d_spatial.weight", "conv_dw",                 ".rel_pos",
        ".patch_merger",         "engram_gate.weight",
    }) |s| if (has(name, s)) return false;
    return !std.mem.eql(u8, name, "position_embd.weight") and !std.mem.eql(u8, name, "token_types.weight");
}

const Group = enum { output, tokens, qkv, value, key, query, attn_out, up, gate, down, other };
fn groupOf(name: []const u8) Group {
    if (std.mem.eql(u8, name, "output.weight")) return .output;
    if (std.mem.eql(u8, name, "token_embd.weight") or std.mem.eql(u8, name, "per_layer_token_embd.weight")) return .tokens;
    if (has(name, "attn_qkv.weight") or has(name, "attn_qkv_gate.weight")) return .qkv;
    if (has(name, "attn_kv_b.weight") or has(name, "attn_v.weight")) return .value;
    if (has(name, "attn_k.weight")) return .key;
    if (has(name, "attn_q.weight")) return .query;
    if (has(name, "attn_output.weight")) return .attn_out;
    if (has(name, "ffn_up")) return .up;
    if (has(name, "ffn_gate")) return .gate;
    if (has(name, "ffn_down")) return .down;
    return .other;
}
/// Tensors `Model.value_tensors` counts.
pub fn isValue(name: []const u8) bool {
    const g = groupOf(name);
    return g == .qkv or g == .value;
}
pub fn needsImportance(q: Quality, name: []const u8, t: Type) bool {
    const g = groupOf(name);
    if (g == .tokens or g == .output) return false;
    return t.needsImportance() or (t == .q2_k and q == .q2_k_s);
}

/// "blk.12.x" is layer 12, anything else comes before all layers.
pub fn layerOf(name: []const u8) i64 {
    if (!std.mem.startsWith(u8, name, "blk.")) return -1;
    const end = std.mem.indexOfScalarPos(u8, name, 4, '.') orelse return -1;
    return std.fmt.parseInt(u32, name[4..end], 10) catch -1;
}
pub fn before(a: []const u8, b: []const u8) bool {
    const la = layerOf(a);
    const lb = layerOf(b);
    return if (la != lb) la < lb else std.mem.lessThan(u8, a, b);
}

pub const Mixer = struct {
    quality: Quality,
    model: Model,
    importance: bool,
    values: u32 = 0,
    downs: u32 = 0,
    gates: u32 = 0,
    ups: u32 = 0,

    /// Type for the next tensor. `width` is its row length, `now` the type it
    /// keeps when the quality does not touch it.
    pub fn pick(m: *Mixer, name: []const u8, width: u64, dims: usize, now: Type) Type {
        if (!mayQuantize(name, dims)) return now;
        const base = m.quality.base();
        if (!base.quantized()) return base;
        return fit(m.choose(name, width, base), width);
    }

    /// Rows that hold no whole blocks get the nearest type with blocks of 32,
    /// or 16 bit numbers.
    fn fit(t: Type, width: u64) Type {
        if (width % t.blockLen() == 0) return t;
        const second: Type = switch (t) {
            .iq2_xxs, .iq2_xs, .iq2_s, .iq3_xxs, .iq3_s, .iq4_xs => .iq4_nl,
            .q2_k, .q3_k => .q4_0,
            .q4_k => .q5_0,
            .q5_k => .q5_1,
            .q6_k => .q8_0,
            else => .f16,
        };
        return if (width % second.blockLen() == 0) second else .f16;
    }

    fn many(i: u32, n: u32) bool {
        return i < n / 8 or i >= 7 * n / 8 or (i -% n / 8) % 3 == 2;
    }
    /// With experts the running number is not the layer: take it from the name.
    fn layer(m: *const Mixer, running: u32, name: []const u8) u32 {
        if (m.model.experts <= 1) return running;
        return std.math.cast(u32, layerOf(name)) orelse running;
    }

    fn choose(m: *Mixer, name: []const u8, width: u64, base: Type) Type {
        const q = m.quality;
        const g = groupOf(name);
        const n = m.model.blocks;
        const eight = m.model.experts == 8;
        const shared = m.model.kv_heads != 0 and m.model.heads / m.model.kv_heads >= 4;
        const two = switch (q) {
            .iq2_xxs, .iq2_xs, .iq2_s, .iq2_m => true,
            else => false,
        };
        const finer_two = q == .iq2_s or q == .iq2_m;
        if (g == .output or (g == .tokens and m.model.tied)) {
            if (q == .q2_k_l) return .q8_0;
            if (width % base.blockLen() != 0) return .q8_0;
            if (two or q == .iq3_xxs) return .q5_k;
            return if (base == .q8_0) .q8_0 else .q6_k;
        }
        if (g == .tokens) return switch (q) {
            .q2_k_l => .q8_0,
            .iq2_xxs, .iq2_xs => .q2_k,
            .iq2_s, .iq2_m, .iq3_xxs => .iq3_s,
            else => base,
        };
        if (two) switch (g) {
            .qkv, .value => {
                m.values += 1;
                if (shared or m.model.experts >= 4) return .q4_k;
                return if (finer_two) .iq3_s else .q2_k;
            },
            .key => return if (eight) .q4_k else base,
            .down => {
                defer m.downs += 1;
                if (m.downs < n / 8) return if (finer_two) .iq3_s else .q2_k;
                return base;
            },
            .attn_out => return if (eight) .q5_k else if (finer_two) .iq3_s else base,
            else => return base,
        };
        switch (g) {
            .qkv, .value => {
                defer m.values += 1;
                if (eight) return .q8_0;
                return switch (q) {
                    .q2_k, .q2_k_l => if (shared) .q4_k else .q3_k,
                    .q2_k_s, .iq3_xs, .iq3_s => if (shared) .q4_k else base,
                    .iq3_xxs => if (shared) .q4_k else if (m.importance) .iq3_xxs else .iq3_s,
                    .iq3_m => .q4_k,
                    .q3_k_m => if (m.values < 2) .q5_k else .q4_k,
                    .q3_k_l => .q5_k,
                    .iq4_nl, .iq4_xs => if (shared) .q5_k else base,
                    .q4_k_m, .q5_k_m => if (many(m.values, m.model.value_tensors)) .q6_k else base,
                    .q4_k_s => if (m.values < 4) .q5_k else base,
                    else => base,
                };
            },
            .key, .query => {
                if (eight and g == .key) return .q8_0;
                return switch (q) {
                    .iq3_xs => .iq3_xxs,
                    .iq3_xxs => .iq2_s,
                    else => base,
                };
            },
            .down => {
                const i = m.layer(m.downs, name);
                defer m.downs += 1;
                return switch (q) {
                    .q2_k, .q2_k_l => .q3_k,
                    .q2_k_s => if (i < n / 8) .q4_k else base,
                    .iq3_xxs => if (m.importance) base else if (i < n / 8) .q4_k else .q3_k,
                    .q3_k_m => if (i < n / 16) .q5_k else .q4_k,
                    .iq3_m => if (i < n / 8 or (eight and many(i, n))) .q4_k else base,
                    .q3_k_l => .q5_k,
                    .q4_k_m, .q5_k_m => if (many(i, n)) .q6_k else base,
                    .iq4_nl, .iq4_xs => if (i < n / 8 and !m.importance) .q5_k else base,
                    .q4_k_s => if (i < n / 8) .q5_k else base,
                    .q4_0 => if (m.importance and i < n / 8) .q4_1 else base,
                    .q5_0 => if (m.importance and i < n / 8) .q5_1 else base,
                    else => base,
                };
            },
            .attn_out => {
                if (eight) return switch (q) {
                    .q2_k, .q2_k_l, .iq3_xs, .iq3_xxs, .q3_k_s, .q3_k_m, .iq4_nl, .q4_k_s, .q4_k_m, .iq3_s, .iq3_m, .iq4_xs => .q5_k,
                    else => base,
                };
                return switch (q) {
                    .q2_k, .q2_k_l => .q3_k,
                    .iq3_xxs => .iq3_s,
                    .q3_k_m, .iq3_m => .q4_k,
                    .q3_k_l => .q5_k,
                    else => base,
                };
            },
            .gate, .up => {
                const running = if (g == .gate) &m.gates else &m.ups;
                const i = m.layer(running.*, name);
                running.* += 1;
                return if (q == .iq3_xs and i >= n / 8 and i < 7 * n / 8) .iq3_xxs else base;
            },
            else => return base,
        }
    }
};

test "mix: order, groups and what stays" {
    const t = std.testing;
    try t.expect(before("output.weight", "blk.0.a") and before("blk.2.z", "blk.10.a") and before("blk.1.a", "blk.1.b"));
    try t.expect(!mayQuantize("blk.0.attn_norm.weight", 2) and !mayQuantize("blk.0.ssm_conv1d.weight", 2) and !mayQuantize("output_norm.weight", 1));
    try t.expect(staysFull("blk.0.ssm_a", 1) and !staysFull("blk.0.indexer.q_proj.weight", 2));
    try t.expect(Quality.fromLabel("q4_k_m") == .q4_k_m and Quality.fromLabel("Q9") == null);
}

test "mix: Q4_K_M gives the outer layers and every third one six bits" {
    var m = Mixer{ .quality = .q4_k_m, .model = .{ .blocks = 16, .heads = 16, .kv_heads = 4, .tied = false, .value_tensors = 16 }, .importance = false };
    try std.testing.expectEqual(Type.q6_k, m.pick("output.weight", 1024, 2, .f16));
    try std.testing.expectEqual(Type.q4_k, m.pick("token_embd.weight", 1024, 2, .f16));
    var six: u32 = 0;
    var buf: [40]u8 = undefined;
    for (0..16) |i| {
        const got = m.pick(try std.fmt.bufPrint(&buf, "blk.{d}.ffn_down.weight", .{i}), 1024, 2, .f16);
        if (got == .q6_k) six += 1 else try std.testing.expectEqual(Type.q4_k, got);
        try std.testing.expectEqual(Type.q4_k, m.pick("blk.0.ffn_up.weight", 1024, 2, .f16));
    }
    try std.testing.expectEqual(@as(u32, 8), six);
    // A row of 48 holds no whole block: 16 bit numbers. A row of 96 holds three of 32.
    try std.testing.expectEqual(Type.f16, m.pick("blk.0.ffn_up.weight", 48, 2, .f32));
    try std.testing.expectEqual(Type.q5_0, m.pick("blk.0.ffn_up.weight", 96, 2, .f32));
    try std.testing.expectEqual(Type.f32, m.pick("blk.0.attn_norm.weight", 1024, 1, .f32));
}
