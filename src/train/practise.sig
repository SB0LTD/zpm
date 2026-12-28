//! The small formats a model can practise: while it learns, its matrices are
//! rounded in every pass as the file of that format will hold them. Two are
//! types of GGUF, the others kinds of safetensors (export/small_formats.sig).
//! Only the weights are rounded; what goes into them is not, also for those
//! kinds whose files say that it is to be when they are used.
const std = @import("std");
const exported = @import("model_export");
const quantize = exported.quantize;
const small = exported.small_formats;

pub const Format = enum {
    q4_0,
    q8_0,
    fp8,
    int8,
    int4,
    nvfp4,
    mxfp4,
    mxfp8,

    /// As the settings call it ("practise_format").
    pub fn word(f: Format) []const u8 {
        return switch (f) {
            .q4_0 => "int4",
            .q8_0 => "int8",
            .int8 => "int8_rows",
            .int4 => "int4_groups",
            else => @tagName(f),
        };
    }
    pub fn fromWord(text: []const u8) ?Format {
        for (std.enums.values(Format)) |f| if (std.mem.eql(u8, f.word(), text)) return f;
        return null;
    }
    /// The type of the file for it, as the export calls it.
    pub fn label(f: Format) []const u8 {
        if (f.block()) |t| return t.label();
        // Its rounding of the weights is also that of the file whose inputs
        // stay as they are; this one can be written without measuring them.
        return if (f == .nvfp4) small.Kind.nvfp4_weights.label() else f.kind().?.label();
    }
    pub fn block(f: Format) ?quantize.Type {
        return switch (f) {
            .q4_0 => .q4_0,
            .q8_0 => .q8_0,
            else => null,
        };
    }
    pub fn kind(f: Format) ?small.Kind {
        return switch (f) {
            .q4_0, .q8_0 => null,
            .fp8 => .fp8,
            .int8 => .int8,
            .int4 => .int4,
            .nvfp4 => .nvfp4,
            .mxfp4 => .mxfp4,
            .mxfp8 => .mxfp8,
        };
    }
    /// Numbers side by side that must fill whole groups.
    pub fn group(f: Format) usize {
        const k = f.kind() orelse return 32;
        // (the card rounds 16 at once)
        return @max(16, k.group() orelse 16);
    }
    /// Its scales hang on the largest number of the matrix, and of those
    /// that are read together with it.
    pub fn needsWhole(f: Format) bool {
        return f == .nvfp4;
    }
    /// Results have 16 bits, and so the scales in the file.
    pub fn row(f: Format, whole: f32) small.Row {
        return .{ .kind = f.kind().?, .number = .bf16, .whole = whole };
    }
};

test "formats to practise have a file" {
    for (std.enums.values(Format)) |f| {
        try std.testing.expectEqual(f, Format.fromWord(f.word()).?);
        try std.testing.expect((f.block() == null) != (f.kind() == null));
        if (f.block() == null) try std.testing.expect(small.Kind.fromLabel(f.label()).?.codes() == f.kind().?.codes());
    }
    try std.testing.expectEqual(null, Format.fromWord("off"));
}
