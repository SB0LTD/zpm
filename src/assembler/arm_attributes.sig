//! The section `.ARM.attributes`: for which processor, float unit and way of calling an object is
//! made ("Addenda to, and Errata in, the ABI for the Arm Architecture", build attributes). Linkers
//! compare it, debuggers and disassemblers choose the instruction set by it.
//!
//! The assembler writes it when the source has one of `.arch`, `.cpu`, `.fpu` and
//! `.eabi_attribute`; a compiler fills in `Values` itself.

const std = @import("std");
const eql = std.mem.eql;

/// The type and the name of the section.
pub const kind = 0x7000_0003;
pub const name = ".ARM.attributes";

pub const Tag = enum(u8) {
    CPU_raw_name = 4,
    CPU_name = 5,
    /// See `Arch`.
    CPU_arch = 6,
    /// 'A', 'R', 'M' or 0.
    CPU_arch_profile = 7,
    /// 1: A32 may be used.
    ARM_ISA_use = 8,
    /// 1: the short instructions, 2: Thumb-2, 3: what the architecture has.
    THUMB_ISA_use = 9,
    /// 1 VFPv1, 2 VFPv2, 3 VFPv3, 4 VFPv3-D16, 5 VFPv4, 6 VFPv4-D16, 7 ARMv8, 8 ARMv8-D16.
    FP_arch = 10,
    WMMX_arch = 11,
    /// 1 NEON, 2 with vfma, 3 ARMv8.
    Advanced_SIMD_arch = 12,
    PCS_config = 13,
    ABI_PCS_R9_use = 14,
    ABI_PCS_RW_data = 15,
    ABI_PCS_RO_data = 16,
    ABI_PCS_GOT_use = 17,
    ABI_PCS_wchar_t = 18,
    ABI_FP_rounding = 19,
    ABI_FP_denormal = 20,
    ABI_FP_exceptions = 21,
    ABI_FP_user_exceptions = 22,
    ABI_FP_number_model = 23,
    ABI_align_needed = 24,
    ABI_align_preserved = 25,
    ABI_enum_size = 26,
    /// 1: no doubles.
    ABI_HardFP_use = 27,
    /// 1: floats are passed in registers for floats.
    ABI_VFP_args = 28,
    ABI_WMMX_args = 29,
    ABI_optimization_goals = 30,
    ABI_FP_optimization_goals = 31,
    CPU_unaligned_access = 34,
    FP_HP_extension = 36,
    ABI_FP_16bit_format = 38,
    MPextension_use = 42,
    /// 0: if the architecture has it, 1: none, 2: also in A32 of ARMv7-A.
    DIV_use = 44,
    DSP_extension = 46,
    MVE_arch = 48,
    PAC_extension = 50,
    BTI_extension = 52,
    nodefaults = 64,
    T2EE_use = 66,
    conformance = 67,
    Virtualization_use = 68,
    MPextension_use_legacy = 70,
    BTI_use = 74,
    PACRET_use = 76,
    _,
};
/// The values of CPU_arch.
pub const Arch = enum(u8) {
    pre_v4,
    v4,
    v4t,
    v5t,
    v5te,
    v5tej,
    v6,
    v6kz,
    v6t2,
    v6k,
    v7,
    v6_m,
    v6s_m,
    v7e_m,
    v8_a,
    v8_r,
    v8_m_base,
    v8_m_main,
    v8_1_m_main = 21,
    v9_a = 22,
    _,
};

/// The numbers a tag can have here.
const count = 80;

pub const Values = struct {
    /// Something has been set at all.
    any: bool = false,
    raw_name: []const u8 = "",
    cpu_name: []const u8 = "",
    conformance: []const u8 = "",
    set: [count]bool = @splat(false),
    /// By a directive of its own, which counts more than what follows from a processor.
    fixed: [count]bool = @splat(false),
    value: [count]u32 = @splat(0),

    pub fn put(v: *Values, tag: Tag, x: u32) void {
        const k = @backingInt(tag);
        v.any = true;
        if (k >= count or v.fixed[k]) return;
        v.set[k] = true;
        v.value[k] = x;
    }
    pub fn arch(v: *Values, x: Arch, profile: u8, a32: u32, thumb: u32) void {
        v.put(.CPU_arch, @backingInt(x));
        v.put(.CPU_arch_profile, profile);
        v.put(.ARM_ISA_use, a32);
        v.put(.THUMB_ISA_use, thumb);
    }

    pub const Problem = error{ UnknownTag, NeedsNumber, NeedsText };
    /// `.eabi_attribute tag, number` or `tag, "text"`.
    pub fn attribute(v: *Values, tag: u32, number: ?u32, text: []const u8) Problem!void {
        switch (tag) {
            4, 5, 67 => {
                if (number != null) return error.NeedsText;
                v.any = true;
                switch (tag) {
                    4 => v.raw_name = text,
                    5 => v.cpu_name = text,
                    else => v.conformance = text,
                }
                return;
            },
            else => {},
        }
        // Behind 32 the odd ones have a text.
        if (tag < 6 or tag == 32 or tag >= count or (tag > 32 and tag & 1 != 0)) return error.UnknownTag;
        const x = number orelse return error.NeedsNumber;
        v.any = true;
        v.set[tag] = true;
        v.fixed[tag] = true;
        v.value[tag] = x;
    }

    /// The contents of the section.
    pub fn write(v: *const Values, buf: []u8) error{NoSpace}![]const u8 {
        return v.writeIn(buf, .little);
    }
    /// The lengths have the order of the file.
    pub fn writeIn(v: *const Values, buf: []u8, order: std.lang.Endian) error{NoSpace}![]const u8 {
        var w: Writer = .{ .buf = buf };
        try w.byte('A');
        try w.word(0);
        try w.text("aeabi");
        const file = w.n;
        // Of the whole file.
        try w.byte(1);
        try w.word(0);
        // This one comes first, whatever its number.
        if (v.conformance.len != 0) {
            try w.leb(67);
            try w.text(v.conformance);
        }
        if (v.raw_name.len != 0) {
            try w.leb(4);
            try w.text(v.raw_name);
        }
        if (v.cpu_name.len != 0) {
            try w.leb(5);
            try w.text(v.cpu_name);
        }
        for (v.set, v.value, 0..) |is, x, k| if (is and (x != 0 or v.fixed[k])) {
            try w.leb(@intCast(k));
            try w.leb(x);
        };
        std.mem.writeInt(u32, buf[1..5], @intCast(w.n - 1), order);
        std.mem.writeInt(u32, buf[file + 1 ..][0..4], @intCast(w.n - file), order);
        return buf[0..w.n];
    }
};
const Writer = struct {
    buf: []u8,
    n: usize = 0,

    fn byte(w: *Writer, x: u8) error{NoSpace}!void {
        if (w.n == w.buf.len) return error.NoSpace;
        w.buf[w.n] = x;
        w.n += 1;
    }
    fn word(w: *Writer, x: u32) error{NoSpace}!void {
        for (0..4) |k| try w.byte(@truncate(x >> @intCast(8 * k)));
    }
    fn text(w: *Writer, s: []const u8) error{NoSpace}!void {
        for (s) |c| try w.byte(c);
        try w.byte(0);
    }
    fn leb(w: *Writer, x: u32) error{NoSpace}!void {
        var left = x;
        while (left >= 0x80) : (left >>= 7) try w.byte(@as(u8, @truncate(left & 0x7f)) | 0x80);
        try w.byte(@intCast(left));
    }
};

/// The number of a tag by its name, with or without "Tag_".
pub fn tagNumber(word: []const u8) ?u32 {
    const n = if (std.mem.startsWith(u8, word, "Tag_")) word[4..] else word;
    // Older names.
    if (eql(u8, n, "VFP_arch")) return 10;
    if (eql(u8, n, "ABI_align8_needed")) return 24;
    if (eql(u8, n, "ABI_align8_preserved")) return 25;
    if (eql(u8, n, "VFP_HP_extension")) return 36;
    return if (std.meta.stringToEnum(Tag, n)) |t| @backingInt(t) else null;
}

const Processor = struct { []const u8, Arch, u8, u32, u32 };
const processors = [_]Processor{
    .{ "armv4", .v4, 0, 1, 0 },
    .{ "armv4t", .v4t, 0, 1, 1 },
    .{ "armv5t", .v5t, 0, 1, 1 },
    .{ "armv5te", .v5te, 0, 1, 1 },
    .{ "armv5tej", .v5tej, 0, 1, 1 },
    .{ "armv6", .v6, 0, 1, 1 },
    .{ "armv6k", .v6k, 0, 1, 1 },
    .{ "armv6z", .v6kz, 0, 1, 1 },
    .{ "armv6kz", .v6kz, 0, 1, 1 },
    .{ "armv6zk", .v6kz, 0, 1, 1 },
    .{ "armv6t2", .v6t2, 0, 1, 2 },
    .{ "armv6-m", .v6_m, 'M', 0, 1 },
    .{ "armv6s-m", .v6s_m, 'M', 0, 1 },
    .{ "armv7", .v7, 0, 1, 2 },
    .{ "armv7-a", .v7, 'A', 1, 2 },
    .{ "armv7a", .v7, 'A', 1, 2 },
    .{ "armv7ve", .v7, 'A', 1, 2 },
    .{ "armv7-r", .v7, 'R', 1, 2 },
    .{ "armv7r", .v7, 'R', 1, 2 },
    .{ "armv7-m", .v7, 'M', 0, 2 },
    .{ "armv7m", .v7, 'M', 0, 2 },
    .{ "armv7e-m", .v7e_m, 'M', 0, 2 },
    .{ "armv7em", .v7e_m, 'M', 0, 2 },
    .{ "armv8-a", .v8_a, 'A', 1, 2 },
    .{ "armv8.1-a", .v8_a, 'A', 1, 2 },
    .{ "armv8.2-a", .v8_a, 'A', 1, 2 },
    .{ "armv8.3-a", .v8_a, 'A', 1, 2 },
    .{ "armv8.4-a", .v8_a, 'A', 1, 2 },
    .{ "armv8.5-a", .v8_a, 'A', 1, 2 },
    .{ "armv8.6-a", .v8_a, 'A', 1, 2 },
    .{ "armv8-r", .v8_r, 'R', 1, 2 },
    .{ "armv8-m.base", .v8_m_base, 'M', 0, 3 },
    .{ "armv8-m.main", .v8_m_main, 'M', 0, 3 },
    .{ "armv8.1-m.main", .v8_1_m_main, 'M', 0, 3 },
    .{ "armv9-a", .v9_a, 'A', 1, 2 },
    // processors
    .{ "arm7tdmi", .v4t, 0, 1, 1 },
    .{ "arm9tdmi", .v4t, 0, 1, 1 },
    .{ "arm926ej-s", .v5tej, 0, 1, 1 },
    .{ "arm1136j-s", .v6, 0, 1, 1 },
    .{ "arm1136jf-s", .v6, 0, 1, 1 },
    .{ "arm1176jz-s", .v6kz, 0, 1, 1 },
    .{ "arm1176jzf-s", .v6kz, 0, 1, 1 },
    .{ "cortex-m0", .v6s_m, 'M', 0, 1 },
    .{ "cortex-m0+", .v6s_m, 'M', 0, 1 },
    .{ "cortex-m0plus", .v6s_m, 'M', 0, 1 },
    .{ "cortex-m1", .v6s_m, 'M', 0, 1 },
    .{ "cortex-m3", .v7, 'M', 0, 2 },
    .{ "cortex-m4", .v7e_m, 'M', 0, 2 },
    .{ "cortex-m7", .v7e_m, 'M', 0, 2 },
    .{ "cortex-m23", .v8_m_base, 'M', 0, 3 },
    .{ "cortex-m33", .v8_m_main, 'M', 0, 3 },
    .{ "cortex-m55", .v8_1_m_main, 'M', 0, 3 },
    .{ "cortex-m85", .v8_1_m_main, 'M', 0, 3 },
    .{ "cortex-r4", .v7, 'R', 1, 2 },
    .{ "cortex-r5", .v7, 'R', 1, 2 },
    .{ "cortex-r7", .v7, 'R', 1, 2 },
    .{ "cortex-r8", .v7, 'R', 1, 2 },
    .{ "cortex-r52", .v8_r, 'R', 1, 2 },
    .{ "cortex-a5", .v7, 'A', 1, 2 },
    .{ "cortex-a7", .v7, 'A', 1, 2 },
    .{ "cortex-a8", .v7, 'A', 1, 2 },
    .{ "cortex-a9", .v7, 'A', 1, 2 },
    .{ "cortex-a12", .v7, 'A', 1, 2 },
    .{ "cortex-a15", .v7, 'A', 1, 2 },
    .{ "cortex-a17", .v7, 'A', 1, 2 },
    .{ "cortex-a32", .v8_a, 'A', 1, 2 },
    .{ "cortex-a35", .v8_a, 'A', 1, 2 },
    .{ "cortex-a53", .v8_a, 'A', 1, 2 },
    .{ "cortex-a55", .v8_a, 'A', 1, 2 },
    .{ "cortex-a57", .v8_a, 'A', 1, 2 },
    .{ "cortex-a72", .v8_a, 'A', 1, 2 },
    .{ "cortex-a73", .v8_a, 'A', 1, 2 },
    .{ "cortex-a75", .v8_a, 'A', 1, 2 },
    .{ "cortex-a76", .v8_a, 'A', 1, 2 },
};
/// `.arch` and `.cpu`. Of one it does not know, only the name is written.
pub fn processor(v: *Values, word: []const u8, is_cpu: bool) void {
    v.any = true;
    // armv8-a+crc
    const plus = std.mem.lastIndexOfScalar(u8, word, '+') orelse word.len;
    for (processors) |p| {
        if (!std.ascii.eqlIgnoreCase(p[0], word) and !std.ascii.eqlIgnoreCase(p[0], word[0..plus])) continue;
        v.arch(p[1], p[2], p[3], p[4]);
        break;
    }
    if (is_cpu) v.cpu_name = word;
}
/// `.fpu`. False: unknown.
pub fn floats(v: *Values, word: []const u8) bool {
    // FP_arch, Advanced_SIMD_arch, ABI_HardFP_use
    const list = [_]struct { []const u8, u32, u32, u32 }{
        .{ "softvfp", 0, 0, 0 },           .{ "none", 0, 0, 0 },                 .{ "vfpv1", 1, 0, 0 },
        .{ "vfp", 2, 0, 0 },               .{ "vfpv2", 2, 0, 0 },                .{ "vfp9", 2, 0, 0 },
        .{ "vfpv3", 3, 0, 0 },             .{ "vfp3", 3, 0, 0 },                 .{ "vfpv3-fp16", 3, 0, 0 },
        .{ "vfpv3-d16", 4, 0, 0 },         .{ "vfpv3-d16-fp16", 4, 0, 0 },       .{ "vfpv3xd", 4, 0, 1 },
        .{ "neon", 3, 1, 0 },              .{ "neon-vfpv3", 3, 1, 0 },           .{ "neon-fp16", 3, 1, 0 },
        .{ "vfpv4", 5, 0, 0 },             .{ "vfpv4-d16", 6, 0, 0 },            .{ "fpv4-sp-d16", 6, 0, 1 },
        .{ "neon-vfpv4", 5, 2, 0 },        .{ "fp-armv8", 7, 0, 0 },             .{ "fpv5-d16", 8, 0, 0 },
        .{ "fpv5-sp-d16", 8, 0, 1 },       .{ "neon-fp-armv8", 7, 3, 0 },        .{ "crypto-neon-fp-armv8", 7, 3, 0 },
        .{ "neon-fp-armv8.1", 7, 4, 0 },   .{ "crypto-neon-fp-armv8.1", 7, 4, 0 },
    };
    for (list) |x| if (std.ascii.eqlIgnoreCase(x[0], word)) {
        v.put(.FP_arch, x[1]);
        v.put(.Advanced_SIMD_arch, x[2]);
        v.put(.ABI_HardFP_use, x[3]);
        return true;
    };
    return false;
}

test "the bytes of the section" {
    var v: Values = .{};
    var buf: [128]u8 = undefined;
    processor(&v, "armv7-a", false);
    try std.testing.expect(floats(&v, "neon"));
    try v.attribute(28, 1, "");
    try v.attribute(67, null, "2.09");
    // 'A', then 35 bytes: the length, the vendor (6) and the part for the whole file (25).
    try std.testing.expectEqualSlices(u8, "A" ++ "\x23\x00\x00\x00" ++ "aeabi\x00" ++ "\x01\x19\x00\x00\x00" ++
        "\x43" ++ "2.09\x00" ++ "\x06\x0a\x07\x41\x08\x01\x09\x02\x0a\x03\x0c\x01\x1c\x01", try v.write(&buf));
    try std.testing.expectError(error.NoSpace, v.write(buf[0..20]));
    try std.testing.expectError(error.UnknownTag, v.attribute(32, 1, ""));
    try std.testing.expectError(error.NeedsNumber, v.attribute(6, null, "x"));
    try std.testing.expectEqual(@as(?u32, 28), tagNumber("Tag_ABI_VFP_args"));
    // One of its own counts more than what follows from the processor, also before it.
    try v.attribute(6, 14, "");
    processor(&v, "cortex-a9", true);
    try std.testing.expectEqual(@as(u32, 14), v.value[6]);
}
