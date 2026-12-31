//! @zpm/cxx: types that a processor has and the languages do not, known without a header: those of ARM64 for
//! SVE (`__SVInt8_t`, `__clang_svint8x2_t`, `__SVBool_t`), those of RISC-V for V (`__rvv_int8m1_t`) and those of
//! PowerPC for its matrix unit (`__vector_pair`). The first two kinds have no size that is known before the program
//! runs: they can be declared and named, but nothing that asks for their size accepts them.
//!
//! A type is a node of the kind `special` whose `b` is a `Special`; its name comes from that.

const std = @import("std");
const base = @import("base.sig");
const unit = @import("unit.sig");
const Target = @import("target.sig").Target;

const Error = base.Error;

pub const Family = enum(u2) { sve, rvv, power };
pub const Element = enum(u4) {
    int8,
    int16,
    int32,
    int64,
    uint8,
    uint16,
    uint32,
    uint64,
    float16,
    float32,
    float64,
    bfloat16,
    /// ARM64: eight bits of a kind that a register says.
    mfloat8,
    /// A predicate or mask.
    bool,
    /// ARM64: a predicate that is a number.
    count,

    pub fn bytes(e: Element) u32 {
        return switch (e) {
            .int8, .uint8, .mfloat8, .bool, .count => 1,
            .int16, .uint16, .float16, .bfloat16 => 2,
            .int32, .uint32, .float32 => 4,
            .int64, .uint64, .float64 => 8,
        };
    }
};
pub const Special = packed struct(u32) {
    family: Family,
    element: Element,
    /// How many vectors it is. PowerPC: how many registers of 16 bytes.
    count: u4 = 1,
    /// RISC-V: how many registers a vector is, as a power of two; of a mask, how many bits an element has.
    group: i4 = 0,
    unused: u18 = 0,

    pub fn of(x: u32) Special {
        return @bitCast(x);
    }
    pub fn raw(s: Special) u32 {
        return @bitCast(s);
    }

    /// As programs write it.
    pub fn name(s: Special, buf: *[40]u8) []const u8 {
        const e = @tagName(s.element);
        const text = switch (s.family) {
            .sve => if (s.element == .bool and s.count > 1)
                std.fmt.bufPrint(buf, "__clang_svboolx{d}_t", .{s.count})
            else if (s.count > 1)
                std.fmt.bufPrint(buf, "__clang_sv{s}x{d}_t", .{ e, s.count })
            else
                std.fmt.bufPrint(buf, "__SV{c}{s}_t", .{ std.ascii.toUpper(e[0]), e[1..] }),
            .rvv => blk: {
                if (s.element == .bool) break :blk std.fmt.bufPrint(buf, "__rvv_bool{d}_t", .{@as(u32, 1) << @intCast(s.group)});
                const part: []const u8 = if (s.group < 0) "mf" else "m";
                const n = @as(u32, 1) << @intCast(@abs(s.group));
                break :blk if (s.count > 1)
                    std.fmt.bufPrint(buf, "__rvv_{s}{s}{d}x{d}_t", .{ e, part, n, s.count })
                else
                    std.fmt.bufPrint(buf, "__rvv_{s}{s}{d}_t", .{ e, part, n });
            },
            .power => return if (s.count == 2) "__vector_pair" else "__vector_quad",
        };
        return text catch unreachable;
    }
    /// Its part of a mangled name: Clang's, whose names GCC has too. Those of ARM64 for several vectors are
    /// as if `arm_sve.h` had declared them.
    pub fn mangled(s: Special, buf: *[40]u8) struct { vendor: bool, name: []const u8 } {
        const own = s.name(buf);
        if (std.mem.cutPrefix(u8, own, "__clang_")) |x| return .{ .vendor = false, .name = x };
        return .{ .vendor = true, .name = own };
    }
    /// In bytes; null: it depends on the machine.
    pub fn size(s: Special) ?u32 {
        return if (s.family == .power) @as(u32, 16) * s.count else null;
    }
};

/// The next type that a processor of this kind has.
const All = struct {
    arch: Target.Arch,
    element: u32 = 0,
    group: i32 = -3,
    count: u32 = 1,

    fn next(a: *All) ?Special {
        while (a.element <= @backingInt(Element.count)) {
            const e: Element = @fromBackingInt(@as(u4, @intCast(a.element)));
            const s: Special = .{
                .family = if (a.arch == .aarch64) .sve else if (a.arch.isPpc()) .power else .rvv,
                .element = e,
                .count = @intCast(a.count),
                .group = @intCast(a.group),
            };
            a.count += 1;
            if (a.count > 8) {
                a.count = 1;
                a.group += 1;
                if (a.group > 6) {
                    a.group = -3;
                    a.element += 1;
                }
            }
            if (exists(s)) return s;
        }
        return null;
    }
    fn exists(s: Special) bool {
        switch (s.family) {
            .sve => return s.group == 0 and s.count <= 4 and switch (s.element) {
                .count => s.count == 1,
                .bool => s.count != 3,
                else => true,
            },
            .power => return s.group == 0 and s.element == .uint8 and (s.count == 2 or s.count == 4),
            .rvv => switch (s.element) {
                .count, .mfloat8 => return false,
                .bool => return s.count == 1 and s.group >= 0,
                else => {
                    // At least one element in 64 bits, and never more than 8 registers.
                    if (s.group > 3 or s.group < @as(i32, std.math.log2_int(u32, s.element.bytes())) - 3) return false;
                    return s.group <= 0 or (@as(u32, s.count) << @intCast(s.group)) <= 8;
                },
            },
        }
    }
};

/// Makes those known whose names the program has somewhere.
pub fn declare(u: *unit.Unit) Error!void {
    const a = u.target.arch;
    if (a != .aarch64 and a != .riscv64 and a != .riscv32 and a != .powerpc64 and a != .powerpc64le) return;
    var all: All = .{ .arch = a };
    while (all.next()) |s| {
        var buf: [40]u8 = undefined;
        const name = u.symbols.find(s.name(&buf)) orelse continue;
        _ = try u.declare(.{ .kind = .alias, .name = name, .loc = 0, .scope = unit.Unit.global, .ty = try u.types.special(s) });
    }
}

test "names of the types of processors" {
    const Case = struct { Target.Arch, u32, []const []const u8 };
    for ([_]Case{
        .{ .aarch64, 13 * 4 + 3 + 1, &.{ "__SVInt8_t", "__SVFloat64_t", "__SVBfloat16_t", "__SVMfloat8_t", "__SVBool_t", "__SVCount_t", "__clang_svfloat64x4_t", "__clang_svboolx2_t", "__clang_svboolx4_t" } },
        .{ .powerpc64le, 2, &.{ "__vector_pair", "__vector_quad" } },
        .{ .riscv64, 0, &.{ "__rvv_int8mf8_t", "__rvv_uint16mf4_t", "__rvv_float32m8_t", "__rvv_int64m1x8_t", "__rvv_int32m2x4_t", "__rvv_int8mf8x8_t", "__rvv_bool64_t", "__rvv_bool1_t", "__rvv_bfloat16m4x2_t" } },
    }) |c| {
        var found: usize = 0;
        var n: u32 = 0;
        var all: All = .{ .arch = c[0] };
        while (all.next()) |s| {
            n += 1;
            var buf: [40]u8 = undefined;
            const name = s.name(&buf);
            for (c[2]) |x| if (std.mem.eql(u8, x, name)) {
                found += 1;
            };
            for ([_][]const u8{ "__rvv_int64mf2_t", "__rvv_int8m4x3_t", "__clang_svboolx3_t" }) |x| try std.testing.expect(!std.mem.eql(u8, x, name));
        }
        try std.testing.expectEqual(c[2].len, found);
        if (c[1] != 0) try std.testing.expectEqual(c[1], n);
    }
}
