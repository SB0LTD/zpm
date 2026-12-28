//! Safetensors in 8 and 4 bits: numbers of one matrix as codes and scales, in
//! the layouts of compressed-tensors, which transformers and vLLM read.
//!
//! Layouts, names and roundings follow its source (Apache-2.0,
//! github.com/vllm-project/compressed-tensors): compressors/{naive,pack,nvfp4,
//! mxfp4,mxfp8}_quantized, quantization/utils/{helpers,mxfp_utils}.py and
//! quantization/quant_scheme.py. A matrix M of rows and columns becomes:
//!
//!   fp8, int8        weight        [rows, cols]     F8_E4M3 or I8
//!                    weight_scale  [rows, 1]        a number of the model's type
//!   fp8-static       the same with one scale for all, and input_scale [1]
//!   int8-w, int4     weight_packed [rows, words]    I32: codes + 128 (+ 8), the
//!                                                   first in the lowest bits
//!                    weight_scale  [rows, cols/128]
//!                    weight_shape  [2]              I64
//!   nvfp4            weight_packed [rows, cols/2]   U8: the first code low
//!                    weight_scale  [rows, cols/16]  F8_E4M3
//!                    weight_global_scale [1]        F32
//!                    input_global_scale  [1]        F32, when it was measured
//!   mxfp4            weight_packed [rows, cols/2]   U8
//!                    weight_scale  [rows, cols/32]  U8: 127 + the power of two
//!   mxfp8            weight        [rows, cols]     F8_E4M3, weight_scale as there
const std = @import("std");
const quantize = @import("quantize.sig");
const pull = @import("json_pull");
const json = @import("json_view.sig");
const Type = quantize.Type;

pub const Error = quantize.Error;

pub const Kind = enum {
    fp8,
    fp8_static,
    int8,
    int8_weights,
    int4,
    nvfp4,
    nvfp4_weights,
    mxfp4,
    mxfp8,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .fp8 => "FP8",
            .fp8_static => "FP8-static",
            .int8 => "INT8",
            .int8_weights => "INT8-W8A16",
            .int4 => "INT4",
            .nvfp4 => "NVFP4",
            .nvfp4_weights => "NVFP4-W4A16",
            .mxfp4 => "MXFP4",
            .mxfp8 => "MXFP8",
        };
    }
    pub fn fromLabel(text: []const u8) ?Kind {
        for (std.enums.values(Kind)) |k| if (std.ascii.eqlIgnoreCase(k.label(), text)) return k;
        return null;
    }
    /// The largest input of every matrix must be known.
    pub fn measured(k: Kind) bool {
        return k == .fp8_static or k == .nvfp4;
    }
    pub fn codes(k: Kind) Codes {
        return switch (k) {
            .fp8, .fp8_static, .mxfp8 => .fp8,
            .int8 => .int8,
            .int8_weights => .packed8,
            .int4 => .packed4,
            .nvfp4, .nvfp4_weights, .mxfp4 => .fp4,
        };
    }
    /// Numbers that share a scale; null: a row, 0: the whole matrix.
    pub fn group(k: Kind) ?usize {
        return switch (k) {
            .fp8, .int8 => null,
            .fp8_static => 0,
            .int8_weights, .int4 => 128,
            .nvfp4, .nvfp4_weights => 16,
            .mxfp4, .mxfp8 => 32,
        };
    }
    pub fn scales(k: Kind) Scales {
        return switch (k) {
            .nvfp4, .nvfp4_weights => .fp8,
            .mxfp4, .mxfp8 => .power,
            else => .number,
        };
    }
    /// Whether rows of this length can be written so.
    pub fn fits(k: Kind, cols: u64) bool {
        const n = k.group() orelse return cols > 0;
        return cols > 0 and (n == 0 or cols % n == 0);
    }
    /// How compressed-tensors calls the layout.
    pub fn format(k: Kind) []const u8 {
        return switch (k) {
            .fp8, .fp8_static => "float-quantized",
            .int8 => "int-quantized",
            .int8_weights, .int4 => "pack-quantized",
            .nvfp4, .nvfp4_weights => "nvfp4-pack-quantized",
            .mxfp4 => "mxfp4-pack-quantized",
            .mxfp8 => "mxfp8-quantized",
        };
    }
    /// How the tensor with the codes ends.
    pub fn codesEnd(k: Kind) []const u8 {
        return switch (k.codes()) {
            .fp8, .int8 => "weight",
            else => "weight_packed",
        };
    }
    /// Bits for a number, scales included.
    pub fn bits(k: Kind) f32 {
        return switch (k) {
            .fp8, .fp8_static, .int8 => 8.02,
            .int8_weights => 8.125,
            .int4 => 4.125,
            .nvfp4, .nvfp4_weights => 4.5,
            .mxfp4 => 4.25,
            .mxfp8 => 8.25,
        };
    }
};
pub const Codes = enum {
    fp8,
    int8,
    packed8,
    packed4,
    fp4,

    pub fn dtype(c: Codes) []const u8 {
        return switch (c) {
            .fp8 => "F8_E4M3",
            .int8 => "I8",
            .packed8, .packed4 => "I32",
            .fp4 => "U8",
        };
    }
    pub fn rowBytes(c: Codes, cols: u64) u64 {
        return switch (c) {
            .fp8, .int8 => cols,
            .packed8 => std.mem.alignForward(u64, cols, 4),
            .packed4 => std.mem.alignForward(u64, (cols + 1) / 2, 4),
            .fp4 => (cols + 1) / 2,
        };
    }
    /// The second number of the tensor's shape.
    pub fn width(c: Codes, cols: u64) u64 {
        return switch (c) {
            .packed8, .packed4 => c.rowBytes(cols) / 4,
            else => c.rowBytes(cols),
        };
    }
    pub fn most(c: Codes) f32 {
        return switch (c) {
            .fp8 => 448,
            .fp4 => 6,
            // Half of all steps, so 127.5 and 7.5.
            .int8, .packed8 => 127.5,
            .packed4 => 7.5,
        };
    }
};
pub const Scales = enum { number, fp8, power };

/// How the rows of one matrix are written. `whole`: the largest number of all,
/// for the kinds that need it.
pub const Row = struct {
    kind: Kind,
    /// Of a scale that is a number: F32, F16 or BF16.
    number: Type = .f32,
    whole: f32 = 0,

    /// Whether `whole` must be known before the first row.
    pub fn needsWhole(r: *const Row) bool {
        return r.kind.scales() == .fp8 or (r.kind.group() orelse 1) == 0;
    }
    pub fn groups(r: *const Row, cols: usize) usize {
        const n = r.kind.group() orelse return 1;
        return if (n == 0) 1 else cols / n;
    }
    fn span(r: *const Row, cols: usize) usize {
        return cols / r.groups(cols);
    }
    pub fn scaleBytes(r: *const Row, cols: usize) usize {
        return r.groups(cols) * @as(usize, switch (r.kind.scales()) {
            .number => if (r.number == .f32) 4 else 2,
            .fp8, .power => 1,
        });
    }
    /// What all scales of an NVFP4 matrix were multiplied by.
    pub fn global(r: *const Row) f32 {
        const x = 448.0 * 6.0 / @max(r.whole, std.math.floatMin(f32));
        return if (std.math.isFinite(x)) x else 1;
    }
    /// The scale of a group with this largest number, as the file holds it.
    fn stored(r: *const Row, most: f32) f32 {
        switch (r.kind.scales()) {
            .number => {
                const x = rounded(r.number, (if ((r.kind.group() orelse 1) == 0) r.whole else most) / r.kind.codes().most());
                return if (x == 0) epsilon(r.number) else x;
            },
            .fp8 => {
                const x = fromFp8(toFp8(r.global() * (most / 6)));
                return if (x == 0) 0.125 else x;
            },
            .power => return @floatFromInt(power(most, if (r.kind.codes() == .fp4) 2 else 8)),
        }
    }
    /// What the codes of such a group are multiplied with.
    fn real(r: *const Row, scale: f32) f32 {
        return switch (r.kind.scales()) {
            .number => scale,
            .fp8 => scale / r.global(),
            .power => std.math.ldexp(@as(f32, 1), @as(i32, @intFromFloat(scale)) - 127),
        };
    }
    pub fn encodeScales(r: *const Row, x: []const f32, out: []u8) Error!void {
        const n = r.span(x.len);
        for (0..r.groups(x.len)) |g| {
            const s = r.stored(try largest(x[g * n ..][0..n]));
            switch (r.kind.scales()) {
                .number => try quantize.encodeRow(r.number, &.{s}, out[g * (if (r.number == .f32) @as(usize, 4) else 2) ..], null, null),
                .fp8 => out[g] = toFp8(s),
                .power => out[g] = @intFromFloat(s),
            }
        }
    }
    pub fn encodeCodes(r: *const Row, x: []const f32, out: []u8) Error!void {
        const n = r.span(x.len);
        const how = r.kind.codes();
        @memset(out[0..@intCast(how.rowBytes(x.len))], 0);
        for (0..r.groups(x.len)) |g| {
            const part = x[g * n ..][0..n];
            const scale = r.real(r.stored(try largest(part)));
            for (part, g * n..) |v, i| {
                const y = v / scale;
                switch (how) {
                    .fp8 => out[i] = toFp8(y),
                    .int8 => out[i] = @bitCast(@as(i8, @intCast(step(y, -128, 127)))),
                    .packed8 => out[i] = @intCast(step(y, -128, 127) + 128),
                    .packed4 => out[i / 2] |= @as(u8, @intCast(step(y, -8, 7) + 8)) << @intCast(4 * (i % 2)),
                    .fp4 => out[i / 2] |= @as(u8, toFp4(y)) << @intCast(4 * (i % 2)),
                }
            }
        }
    }
    /// One row back: `given` is the matrix's weight_global_scale, or 1.
    pub fn decode(r: *const Row, codes: []const u8, scales: []const u8, given: f32, out: []f32) Error!void {
        const n = r.span(out.len);
        for (0..r.groups(out.len)) |g| {
            var s: [1]f32 = undefined;
            const scale = switch (r.kind.scales()) {
                .number => blk: {
                    const size: usize = if (r.number == .f32) 4 else 2;
                    try quantize.decodeRow(r.number, scales[g * size ..][0..size], &s);
                    break :blk s[0];
                },
                .fp8 => fromFp8(scales[g]) / given,
                .power => std.math.ldexp(@as(f32, 1), @as(i32, scales[g]) - 127),
            };
            for (out[g * n ..][0..n], g * n..) |*o, i| o.* = scale * switch (r.kind.codes()) {
                .fp8 => fromFp8(codes[i]),
                .int8 => @as(f32, @floatFromInt(@as(i8, @bitCast(codes[i])))),
                .packed8 => @as(f32, @floatFromInt(@as(i32, codes[i]) - 128)),
                .packed4 => @as(f32, @floatFromInt(@as(i32, half(codes, i)) - 8)),
                .fp4 => fromFp4(half(codes, i)),
            };
        }
    }

    /// A row as it is after writing and reading it, in its place. For
    /// matrices that learn: F is f32 or f64.
    pub fn round(r: *const Row, comptime F: type, x: []F) Error!void {
        const n = r.span(x.len);
        const how = r.kind.codes();
        for (0..r.groups(x.len)) |g| {
            const part = x[g * n ..][0..n];
            var most: f32 = 0;
            for (part) |v| {
                const one: f32 = @floatCast(v);
                if (!(@abs(one) <= std.math.floatMax(f32))) return error.NonFiniteWeight;
                most = @max(most, @abs(one));
            }
            const scale = r.real(r.stored(most));
            for (part) |*v| {
                const y = @as(f32, @floatCast(v.*)) / scale;
                v.* = scale * switch (how) {
                    .fp8 => fromFp8(toFp8(y)),
                    .int8, .packed8 => @as(f32, @floatFromInt(step(y, -128, 127))),
                    .packed4 => @as(f32, @floatFromInt(step(y, -8, 7))),
                    .fp4 => fromFp4(toFp4(y)),
                };
            }
        }
    }
};
fn half(codes: []const u8, i: usize) u4 {
    return @truncate(codes[i / 2] >> @intCast(4 * (i % 2)));
}
pub fn largest(x: []const f32) Error!f32 {
    var most: f32 = 0;
    for (x) |v| {
        if (!(@abs(v) <= std.math.floatMax(f32))) return error.NonFiniteWeight;
        most = @max(most, @abs(v));
    }
    return most;
}
fn rounded(t: Type, x: f32) f32 {
    return switch (t) {
        .f16 => quantize.fromHalf(quantize.toHalf(x)),
        .bf16 => quantize.fromBrain(quantize.toBrain(x)),
        else => x,
    };
}
/// The distance from 1 to the next number.
fn epsilon(t: Type) f32 {
    return switch (t) {
        .f16 => 0.0009765625,
        .bf16 => 0.0078125,
        else => std.math.floatEps(f32),
    };
}
/// The power of two of a group of an MX format, plus 127.
fn power(most: f32, below: u32) u8 {
    // From 1.75 on the next power is nearer to what the codes can hold.
    const bits = @as(u32, @bitCast(most)) +% (1 << 21);
    const exponent = (bits >> 23) & 0xff;
    // (nothing but zeros: the reference stores the smallest that is not 0)
    if (most == 0 or exponent <= below) return 1;
    return @intCast(@min(exponent - below, 254));
}
/// To the nearest whole number, of two the even one.
fn step(x: f32, low: i32, high: i32) i32 {
    const y = std.math.clamp(x, @as(f32, @floatFromInt(low)), @as(f32, @floatFromInt(high)));
    const moved: i32 = @bitCast(@as(f32, y + 12582912.0));
    return (moved & 0x007fffff) - 0x00400000;
}

/// 8 bits as E4M3 without endless numbers; what is larger becomes the largest.
pub fn toFp8(x: f32) u8 {
    const sign: u8 = if (@as(u32, @bitCast(x)) >> 31 != 0) 0x80 else 0;
    const a: @TypeOf(@abs(x)) = @min(@abs(x), 448);
    // Below the smallest normal number the steps are all alike.
    if (a < 0.015625) return sign | @as(u8, @intCast(step(a * 512, 0, 8)));
    const bits: u32 = @bitCast(a);
    return sign | @as(u8, @intCast(((bits + 0x7ffff + ((bits >> 20) & 1)) >> 20) - 960));
}
pub fn fromFp8(code: u8) f32 {
    const exponent: i32 = (code >> 3) & 15;
    const rest: f32 = @floatFromInt(code & 7);
    const a = if (code & 0x7f == 0x7f) std.math.nan(f32) else if (exponent == 0) rest / 512 else std.math.ldexp(1 + rest / 8, exponent - 7);
    return if (code & 0x80 != 0) -a else a;
}
/// The same with 5 bits for the power (E5M2), which files of pictures use.
pub fn fromFp8Wide(code: u8) f32 {
    return quantize.fromHalf(@as(u16, code) << 8);
}
const fp4_values = [8]f32{ 0, 0.5, 1, 1.5, 2, 3, 4, 6 };
pub fn toFp4(x: f32) u4 {
    const a = @abs(x);
    const i: u4 = if (a <= 0.25) 0 else if (a < 0.75) 1 else if (a <= 1.25) 2 else if (a < 1.75) 3 else if (a <= 2.5) 4 else if (a < 3.5) 5 else if (a <= 5) 6 else 7;
    return if (x < 0) i | 8 else i;
}
pub fn fromFp4(code: u4) f32 {
    const a = fp4_values[code & 7];
    return if (code & 8 != 0) -a else a;
}

// ── Which matrices ──────────────────────────────────────────────────────────

/// The module of a weight that such a file holds in few bits: a matrix that
/// numbers are multiplied with. Tables of words, norms, the last matrix,
/// routers, layers with a state, and all that sees or hears stay whole, as in
/// the makers' own recipes (github.com/vllm-project/llm-compressor, examples).
pub fn moduleOf(name: []const u8, n_dims: usize) ?[]const u8 {
    if (n_dims != 2 or !std.mem.endsWith(u8, name, ".weight")) return null;
    const module = name[0 .. name.len - ".weight".len];
    const last = module[if (std.mem.lastIndexOfScalar(u8, module, '.')) |i| i + 1 else 0..];
    for ([_][]const u8{ "embed", "wte", "wpe", "norm", "codebook" }) |part| if (std.mem.indexOf(u8, last, part) != null) return null;
    return module;
}
pub fn staysWhole(module: []const u8) bool {
    if (std.mem.endsWith(u8, module, "lm_head")) return true;
    for ([_][]const u8{ ".gate", ".router", ".router.layer", ".shared_expert_gate" }) |end| if (std.mem.endsWith(u8, module, end)) return true;
    for ([_][]const u8{ "visual.", "vision", "audio", "projector", "connector.", "merger.", "vit.", "encoder.", "linear_attn.", "talker.", "mtp.", ".ple", "depth" }) |part| if (std.mem.indexOf(u8, module, part) != null) return true;
    return false;
}

/// The setting `quantization_config` of config.json. `ignore`: a JSON list.
pub fn writeConfig(w: *pull.Writer, k: Kind, ignore: []const u8) void {
    w.beginObject();
    w.key("config_groups");
    w.beginObject();
    w.key("group_0");
    w.beginObject();
    w.key("targets");
    w.beginArray();
    w.string("Linear");
    w.endArray();
    w.key("weights");
    writeArgs(w, k, false);
    w.key("input_activations");
    switch (k) {
        .int8_weights, .int4, .nvfp4_weights => w.null_(),
        else => writeArgs(w, k, true),
    }
    w.key("output_activations");
    w.null_();
    w.field("format", k.format());
    w.endObject();
    w.endObject();
    w.field("quant_method", "compressed-tensors");
    w.key("kv_cache_scheme");
    w.null_();
    w.field("format", k.format());
    w.field("quantization_status", "compressed");
    w.key("global_compression_ratio");
    w.null_();
    w.key("ignore");
    w.raw(ignore);
    w.endObject();
}
fn writeArgs(w: *pull.Writer, k: Kind, input: bool) void {
    const float = switch (k) {
        .int8, .int8_weights, .int4 => false,
        else => true,
    };
    w.beginObject();
    w.key("num_bits");
    w.int(switch (k.codes()) {
        .packed4, .fp4 => 4,
        else => 8,
    });
    w.field("type", if (float) "float" else "int");
    w.key("symmetric");
    w.boolean(true);
    const group: ?usize = switch (k) {
        .fp8, .fp8_static, .int8 => null,
        else => k.group(),
    };
    w.key("group_size");
    if (group) |n| w.int(@intCast(n)) else w.null_();
    w.field("strategy", switch (k) {
        .fp8, .int8 => if (input) "token" else "channel",
        .fp8_static => "tensor",
        .int8_weights, .int4, .mxfp4, .mxfp8 => "group",
        .nvfp4, .nvfp4_weights => "tensor_group",
    });
    w.key("dynamic");
    if (!input or k == .fp8_static) w.boolean(false) else if (k == .nvfp4) w.string("local") else w.boolean(true);
    w.key("observer");
    if (k == .nvfp4) w.string(if (input) "static_minmax" else "minmax") else if (input and k != .fp8_static) w.null_() else w.string("minmax");
    w.key("observer_kwargs");
    w.beginObject();
    w.endObject();
    switch (k.scales()) {
        .number => {},
        .fp8 => w.field("scale_dtype", "torch.float8_e4m3fn"),
        .power => w.field("scale_dtype", "torch.uint8"),
    }
    w.endObject();
}
/// Which of these kinds a `quantization_config` tells of. Null: another
/// program's, or one with parts that are not read here.
pub fn readConfig(v: json.Value) ?Kind {
    if (!(v.get("quant_method") orelse return null).is("compressed-tensors")) return null;
    const groups = v.get("config_groups") orelse return null;
    var it = groups.members();
    const first = it.next() orelse return null;
    if (it.next() != null) return null;
    const weights = first.value.get("weights") orelse return null;
    if (!((weights.get("symmetric") orelse return null).boolean() orelse return null)) return null;
    const format = (v.get("format") orelse return null).word() orelse return null;
    const bits = (weights.get("num_bits") orelse return null).int() orelse return null;
    const strategy = (weights.get("strategy") orelse return null).word() orelse return null;
    const size = if (weights.get("group_size")) |x| x.int() else null;
    return for (std.enums.values(Kind)) |k| {
        if (!std.mem.eql(u8, k.format(), format)) continue;
        if (bits != @as(i64, switch (k.codes()) {
            .packed4, .fp4 => 4,
            else => 8,
        })) continue;
        const mine: []const u8 = switch (k) {
            .fp8, .int8 => "channel",
            .fp8_static => "tensor",
            .nvfp4, .nvfp4_weights => "tensor_group",
            else => "group",
        };
        if (!std.mem.eql(u8, mine, strategy)) continue;
        if (k.group()) |n| if (n > 0 and size != @as(i64, @intCast(n))) continue;
        break k;
    } else null;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "small_formats: every code of FP8 and FP4 comes back" {
    for (0..256) |i| {
        const code: u8 = @intCast(i);
        if (code & 0x7f == 0x7f) continue;
        try testing.expectEqual(code, toFp8(fromFp8(code)));
    }
    try testing.expectEqual(@as(f32, 448), fromFp8(0x7e));
    try testing.expectEqual(@as(f32, 0.015625), fromFp8(0x08));
    try testing.expectEqual(@as(f32, 1), fromFp8(0x38));
    try testing.expectEqual(@as(u8, 0x7e), toFp8(1e9));
    // Half way: to the even one. 1.0625 lies between 1 and 1.125.
    try testing.expectEqual(@as(u8, 0x38), toFp8(1.0625));
    try testing.expectEqual(@as(u8, 0x3a), toFp8(1.1875));
    try testing.expectEqual(@as(u8, 0x08), toFp8(0.0156));
    try testing.expectEqual(@as(f32, 57344), fromFp8Wide(0x7b));
    try testing.expectEqual(@as(f32, -1), fromFp8Wide(0xbc));
    for (0..16) |i| if (i != 8) try testing.expectEqual(@as(u4, @intCast(i)), toFp4(fromFp4(@intCast(i))));
    for ([_]f32{ 0.25, 0.26, 0.75, 1.25, 1.75, 2.5, 3.5, 5, 5.1, -3.2 }, [_]f32{ 0, 0.5, 1, 1, 2, 2, 4, 4, 6, -3 }) |x, y| try testing.expectEqual(y, fromFp4(toFp4(x)));
}
test "small_formats: powers of two" {
    // 1.5 * 2^3 with 4 bits: 2^(3-2). From 1.75 on one more.
    try testing.expectEqual(@as(u8, 128), power(12, 2));
    try testing.expectEqual(@as(u8, 129), power(14, 2));
    try testing.expectEqual(@as(u8, 119), power(1, 8));
    try testing.expectEqual(@as(u8, 1), power(0, 2));
}
test "small_formats: whole numbers, of two the even one" {
    for ([_]f32{ 0.5, 1.5, -0.5, -2.5, 200, -200 }, [_]i32{ 0, 2, 0, -2, 127, -128 }) |x, y| try testing.expectEqual(y, step(x, -128, 127));
}
test "small_formats: a row there and back in every kind" {
    var x: [256]f32 = undefined;
    var seed: u64 = 7;
    for (&x) |*v| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        v.* = (@as(f32, @floatFromInt(@as(u32, @truncate(seed >> 33)))) / 2147483648.0 - 0.5) * 0.2;
    }
    const whole = try largest(&x);
    for (std.enums.values(Kind)) |k| for ([_]Type{ .f32, .bf16 }) |number| {
        const r: Row = .{ .kind = k, .number = number, .whole = whole };
        var codes: [256]u8 = undefined;
        var scales: [64]u8 = undefined;
        var back: [256]f32 = undefined;
        try r.encodeCodes(&x, &codes);
        try r.encodeScales(&x, &scales);
        try r.decode(&codes, &scales, if (k.scales() == .fp8) r.global() else 1, &back);
        // The widest step between two codes, against the largest number.
        const wide: f32 = switch (k.codes()) {
            .fp8 => 0.065,
            .int8, .packed8 => 0.012,
            .packed4 => 0.08,
            .fp4 => 0.27,
        };
        for (x, back) |a, b| try testing.expectApproxEqAbs(a, b, whole * wide);
    };
    const zeros: [32]f32 = @splat(0);
    var out: [32]f32 = undefined;
    for ([_]Kind{ .fp8, .int8, .nvfp4, .mxfp4, .mxfp8 }) |k| {
        const r: Row = .{ .kind = k };
        var codes: [32]u8 = undefined;
        var scales: [8]u8 = undefined;
        try r.encodeCodes(&zeros, &codes);
        try r.encodeScales(&zeros, &scales);
        try r.decode(&codes, &scales, if (k.scales() == .fp8) r.global() else 1, &out);
        try testing.expectEqualSlices(f32, &zeros, &out);
    }
    try testing.expectError(error.NonFiniteWeight, largest(&.{ 1, std.math.nan(f32) }));
}
test "small_formats: where the codes lie" {
    var x: [128]f32 = @splat(0);
    x[0] = 7.5;
    x[1] = -7.5;
    x[2] = 1;
    var codes: [64]u8 = undefined;
    const four: Row = .{ .kind = .int4 };
    try four.encodeCodes(&x, &codes);
    // 7, -8 and 1, each with 8 added, the first in the low half.
    try testing.expectEqualSlices(u8, &.{ 0x0f, 0x89 }, codes[0..2]);
    x[0] = 6;
    x[1] = -3;
    const nv: Row = .{ .kind = .nvfp4, .whole = 6 };
    try nv.encodeCodes(&x, &codes);
    try testing.expectEqual(@as(u8, 0x7 | (0xd << 4)), codes[0]);
    var scales: [8]u8 = undefined;
    try nv.encodeScales(&x, &scales);
    try testing.expectEqual(@as(f32, 448), nv.global());
    try testing.expectEqual(@as(u8, 0x7e), scales[0]);
}
test "small_formats: which matrices, and the settings read back" {
    try testing.expectEqualStrings("model.layers.0.mlp.up_proj", moduleOf("model.layers.0.mlp.up_proj.weight", 2).?);
    for ([_][]const u8{ "model.embed_tokens.weight", "model.norm.weight", "model.layers.0.input_layernorm.weight", "model.layers.0.self_attn.q_proj.bias" }) |n| try testing.expect(moduleOf(n, 2) == null);
    try testing.expect(moduleOf("model.layers.0.conv.conv.weight", 3) == null);
    try testing.expect(staysWhole("model.layers.3.mlp.gate") and staysWhole("lm_head") and staysWhole("model.visual.blocks.0.attn.qkv"));
    try testing.expect(!staysWhole("model.layers.3.mlp.gate_proj") and !staysWhole("model.layers.3.mlp.experts.7.up_proj"));
    for (std.enums.values(Kind)) |k| {
        var room: [4096]u8 = undefined;
        var w = pull.Writer.init(&room);
        writeConfig(&w, k, "[\"lm_head\"]");
        try testing.expect(!w.overflow);
        const back = readConfig(json.Value.parse(w.bytes()).?).?;
        try testing.expect(back == k or (back == .nvfp4 and k == .nvfp4_weights));
        try testing.expect(back.codes() == k.codes() and back.group() == k.group());
        try testing.expectEqual(k, Kind.fromLabel(k.label()).?);
    }
    try testing.expect(readConfig(json.Value.parse("{\"quant_method\":\"bitsandbytes\"}").?) == null);
}
