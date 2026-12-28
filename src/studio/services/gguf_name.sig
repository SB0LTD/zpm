//! What a GGUF file name says: which quantization it holds, whether it is one
//! part of a split model, and whether it is a helper file (vision projector,
//! draft model, importance matrix). Used for remote listings and local scans.
const std = @import("std");
const text = @import("text.sig");

pub const Role = enum {
    model,
    /// Vision or audio projector ("mmproj").
    projector,
    /// Draft model for speculative decoding.
    draft,
    /// Importance matrix: input for quantizing, not a model.
    imatrix,
    /// A model's lookup table in another precision.
    table,
};

pub const Name = struct {
    /// File name without folder, extension and split suffix.
    stem: []const u8,
    role: Role,
    /// 1-based part number and part count; 1 of 1 for a single file.
    part: u32 = 1,
    parts: u32 = 1,
    /// As written in the name ("UD-Q4_K_XL", "f16"); empty when absent.
    quant: []const u8 = "",
};

/// Most parts a split model may have here.
pub const max_parts: usize = 1024;

pub fn isGguf(path: []const u8) bool {
    return path.len > 5 and text.eqlFold(path[path.len - 5 ..], ".gguf");
}

/// "Model-engram-Q5_1.gguf_file": a GGUF file that is no model, and is called
/// so to be kept out of the lists of models.
pub fn isTable(path: []const u8) bool {
    if (!endsFold(path, ".gguf_file")) return false;
    const at = if (std.mem.findLastAny(u8, path, "\\/")) |i| i + 1 else 0;
    return text.findFold(path[at..], "engram") != null;
}

pub const Split = struct { stem: []const u8, part: u32, parts: u32 };

/// "x-00002-of-00005" gives x, 2, 5. Null when there is no such suffix or it
/// is nonsense (part 0, part above the count).
pub fn splitSuffix(stem: []const u8) ?Split {
    const of = std.mem.findLast(u8, stem, "-of-") orelse return null;
    const count = text.parseU64(stem[of + 4 ..]) orelse return null;
    const dash = std.mem.findScalarLast(u8, stem[0..of], '-') orelse return null;
    const part = text.parseU64(stem[dash + 1 .. of]) orelse return null;
    if (of - dash - 1 < 3 or part == 0 or part > count or count > max_parts) return null;
    return .{ .stem = stem[0..dash], .part = @intCast(part), .parts = @intCast(count) };
}

/// Parse a path ending in ".gguf" (any slash style), or a lookup table's;
/// null for other files.
pub fn parse(path: []const u8) ?Name {
    if (isTable(path)) {
        const from = if (std.mem.findLastAny(u8, path, "\\/")) |i| i + 1 else 0;
        const stem = path[from .. path.len - ".gguf_file".len];
        return .{ .stem = stem, .role = .table, .quant = quantLabel(stem) };
    }
    if (!isGguf(path)) return null;
    const at = if (std.mem.findLastAny(u8, path, "\\/")) |i| i + 1 else 0;
    const dir = path[0..at -| 1];
    const file = path[at .. path.len - 5];
    var name: Name = .{ .stem = file, .role = .model };
    if (splitSuffix(file)) |s| {
        name.stem = s.stem;
        name.part = s.part;
        name.parts = s.parts;
    }
    if (text.findFold(file, "mmproj") != null) {
        name.role = .projector;
    } else if (text.findFold(file, "imatrix") != null) {
        name.role = .imatrix;
    } else if (startsFold(file, "mtp-") or startsFold(file, "draft-") or endsFold(name.stem, "-draft") or (endsFold(name.stem, "-mtp") and !endsFold(name.stem, "-no-mtp")) or
        text.findFold(file, "dflash") != null or text.findFold(file, "dspark") != null or
        endsFold(dir, "\\mtp") or endsFold(dir, "/mtp") or text.eqlFold(dir, "mtp"))
    {
        name.role = .draft;
    }
    name.quant = quantLabel(name.stem);
    // Split models often sit in a folder named after the quantization.
    if (name.quant.len == 0 and dir.len > 0) {
        const parent = if (std.mem.findLastAny(u8, dir, "\\/")) |i| dir[i + 1 ..] else dir;
        name.quant = quantLabel(parent);
    }
    return name;
}

fn startsFold(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and text.eqlFold(s[0..prefix.len], prefix);
}
fn endsFold(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and text.eqlFold(s[s.len - suffix.len ..], suffix);
}

/// The last quantization label in `s`, or "".
pub fn quantLabel(s: []const u8) []const u8 {
    var found: []const u8 = "";
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (i > 0 and std.ascii.isAlphanumeric(s[i - 1])) continue;
        const n = labelLength(s[i..]);
        if (n == 0) continue;
        const start = if (i >= 3 and text.eqlFold(s[i - 3 .. i], "UD-") and (i == 3 or !std.ascii.isAlphanumeric(s[i - 4]))) i - 3 else i;
        found = s[start .. i + n];
        i += n - 1;
    }
    return found;
}

/// Length of a label that starts `s`: Q4_K_M, IQ2_XXS, TQ1_0, F16, BF16,
/// FP32, MXFP4_MOE and so on; 0 when none does.
fn labelLength(s: []const u8) usize {
    for ([_][]const u8{ "MXFP4_MOE", "MXFP4", "BF16", "FP16", "FP32", "F16", "F32", "F64" }) |word| {
        if (startsFold(s, word) and (s.len == word.len or !std.ascii.isAlphanumeric(s[word.len]))) return word.len;
    }
    var i: usize = 0;
    if (s.len > 0 and (s[0] == 'I' or s[0] == 'i' or s[0] == 'T' or s[0] == 't')) i = 1;
    if (i + 1 >= s.len or (s[i] != 'Q' and s[i] != 'q') or !std.ascii.isDigit(s[i + 1])) return 0;
    i += 2;
    if (i < s.len and std.ascii.isAlphanumeric(s[i])) return 0; // "q8abc", "Q16"
    // "_K", "_K_M", "_XXS", "_0", "_4_8": short groups after underscores.
    while (i < s.len and s[i] == '_') {
        var j = i + 1;
        while (j < s.len and std.ascii.isAlphanumeric(s[j])) j += 1;
        const group = s[i + 1 .. j];
        const known = (group.len == 1 and (std.ascii.isDigit(group[0]) or isOneOf(group, &.{ "K", "S", "M", "L", "P" }))) or
            isOneOf(group, &.{ "XS", "XXS", "XL", "XXL", "NL" });
        if (!known) break;
        i = j;
    }
    return i;
}

fn isOneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |item| if (text.eqlFold(s, item)) return true;
    return false;
}

/// Which parts of a split model have been seen.
pub const PartSet = struct {
    bits: [max_parts / 64]u64 = @splat(0),
    count: u32 = 0,

    /// False when this part was seen before.
    pub fn add(self: *PartSet, part: u32) bool {
        const i = part - 1;
        const bit = @as(u64, 1) << @intCast(i % 64);
        if (self.bits[i / 64] & bit != 0) return false;
        self.bits[i / 64] |= bit;
        self.count += 1;
        return true;
    }
};

/// The label llama.cpp's general.file_type number stands for.
pub fn fileTypeLabel(file_type: u32) []const u8 {
    return switch (file_type) {
        0 => "F32",
        1 => "F16",
        2 => "Q4_0",
        3 => "Q4_1",
        7 => "Q8_0",
        8 => "Q5_0",
        9 => "Q5_1",
        10 => "Q2_K",
        11 => "Q3_K_S",
        12 => "Q3_K_M",
        13 => "Q3_K_L",
        14 => "Q4_K_S",
        15 => "Q4_K_M",
        16 => "Q5_K_S",
        17 => "Q5_K_M",
        18 => "Q6_K",
        19 => "IQ2_XXS",
        20 => "IQ2_XS",
        21 => "Q2_K_S",
        22 => "IQ3_XS",
        23 => "IQ3_XXS",
        24 => "IQ1_S",
        25 => "IQ4_NL",
        26 => "IQ3_S",
        27 => "IQ3_M",
        28 => "IQ2_S",
        29 => "IQ2_M",
        30 => "IQ4_XS",
        31 => "IQ1_M",
        32 => "BF16",
        36 => "TQ1_0",
        37 => "TQ2_0",
        38 => "MXFP4_MOE",
        else => "",
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

fn expectName(path: []const u8, stem: []const u8, role: Role, part: u32, parts: u32, quant: []const u8) !void {
    const n = parse(path) orelse return error.NotGguf;
    try testing.expectEqualStrings(stem, n.stem);
    try testing.expectEqual(role, n.role);
    try testing.expectEqual(part, n.part);
    try testing.expectEqual(parts, n.parts);
    try testing.expectEqualStrings(quant, n.quant);
}

test "gguf_name: labels, splits and roles" {
    try expectName("Qwen3-8B-Q4_K_M.gguf", "Qwen3-8B-Q4_K_M", .model, 1, 1, "Q4_K_M");
    try expectName("UD-Q2_K_XL/M-UD-Q2_K_XL-00002-of-00005.gguf", "M-UD-Q2_K_XL", .model, 2, 5, "UD-Q2_K_XL");
    try expectName("BF16/model-00001-of-00002.gguf", "model", .model, 1, 2, "BF16");
    try expectName("mmproj-F16.gguf", "mmproj-F16", .projector, 1, 1, "F16");
    try expectName("llama-2-7b.Q5_K_S.gguf", "llama-2-7b.Q5_K_S", .model, 1, 1, "Q5_K_S");
    try expectName("model-q8_0.GGUF", "model-q8_0", .model, 1, 1, "q8_0");
    try expectName("gemma-IQ3_XXS.gguf", "gemma-IQ3_XXS", .model, 1, 1, "IQ3_XXS");
    try expectName("x.imatrix.gguf", "x.imatrix", .imatrix, 1, 1, "");
    try expectName("ggml-model-Q4_0_4_8.gguf", "ggml-model-Q4_0_4_8", .model, 1, 1, "Q4_0_4_8");
    try expectName("gpt-oss-mxfp4.gguf", "gpt-oss-mxfp4", .model, 1, 1, "mxfp4");
    try expectName("Model-Q4_K_M_v2.gguf", "Model-Q4_K_M_v2", .model, 1, 1, "Q4_K_M");
    try expectName("Qwen3.5-9B-Q4_K_M-no-mtp.gguf", "Qwen3.5-9B-Q4_K_M-no-mtp", .model, 1, 1, "Q4_K_M");
    try expectName("Qwen3.5-9B-Q4_K_M-mtp.gguf", "Qwen3.5-9B-Q4_K_M-mtp", .draft, 1, 1, "Q4_K_M");
    try expectName("engram/Qwen4-35B-A3B-engram-Q5_1.gguf_file", "Qwen4-35B-A3B-engram-Q5_1", .table, 1, 1, "Q5_1");
    try testing.expect(parse("x/engram/readme.gguf_file") == null and parse("a-engram-Q5_1.txt") == null);
    try expectName("plain.gguf", "plain", .model, 1, 1, "");
    try testing.expect(parse("model.safetensors") == null);
    try testing.expect(splitSuffix("a-00006-of-00005") == null);
    try testing.expect(splitSuffix("a-00000-of-00005") == null);
    try testing.expect(splitSuffix("king-of-1") == null);
}

test "gguf_name: part set" {
    var set: PartSet = .{};
    try testing.expect(set.add(1));
    try testing.expect(set.add(max_parts));
    try testing.expect(!set.add(1));
    try testing.expectEqual(@as(u32, 2), set.count);
}
