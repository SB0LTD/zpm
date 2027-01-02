//! What an `asm` says about its operands: GCC's letters, which Sig uses as well, with LLVM's
//! `{register}` form. `parse` reads one text; `place` gives registers to all operands of an `asm`
//! for a compiler that has no better way to choose.

const std = @import("std");
const types = @import("types.sig");
const arm64 = @import("arm64.sig");
const arm32 = @import("arm.sig");
const inline_asm = @import("inline_asm.sig");

const Error = types.Error;
const Diag = types.Diag;
const Arch = types.Arch;
const eql = std.mem.eql;

/// Bit n: register n of its kind.
pub const Registers = struct {
    general: u32 = 0,
    /// SSE and AVX, or the vectors of ARM64, or the floating-point registers of RISC-V.
    vector: u32 = 0,
    x87: u8 = 0,
    mmx: u8 = 0,
    /// AVX-512.
    mask: u8 = 0,

    pub fn any(r: Registers) bool {
        return r.general != 0 or r.vector != 0 or r.x87 != 0 or r.mmx != 0 or r.mask != 0;
    }
};
/// Which numbers may stand in the instruction.
pub const Immediate = union(enum) {
    any,
    range: struct { min: i64, max: i64 },
    /// 0xff, 0xffff, 0xffffffff
    zero_extension,
    /// ARM64
    add,
    add_negative,
    bitmask32,
    bitmask64,
    mov32,
    mov64,
    /// ARM: the number, its complement or its negative is a constant of A32, or of T32.
    turned,
    turned_not,
    turned_negative,
    pattern,
    pattern_not,
    pattern_negative,

    pub fn fits(i: Immediate, v: i64) bool {
        return switch (i) {
            .any => true,
            .range => |r| v >= r.min and v <= r.max,
            .zero_extension => v == 0xff or v == 0xffff or v == 0xffff_ffff,
            .add => v >= 0 and (v <= 0xfff or (v & 0xfff == 0 and v <= 0xfff000)),
            .add_negative => v <= 0 and v > std.math.minInt(i64) and (Immediate{ .add = {} }).fits(-v),
            .turned, .turned_not, .turned_negative, .pattern, .pattern_not, .pattern_negative => {
                if (v < -0x8000_0000 or v > 0xffff_ffff) return false;
                const w: u32 = @truncate(@as(u64, @bitCast(v)));
                return switch (i) {
                    .turned => arm32.turned(w) != null,
                    .turned_not => arm32.turned(~w) != null,
                    .turned_negative => arm32.turned(0 -% w) != null,
                    .pattern => arm32.pattern(w) != null,
                    .pattern_not => arm32.pattern(~w) != null,
                    else => arm32.pattern(0 -% w) != null,
                };
            },
            .bitmask32 => v >= -0x8000_0000 and v <= 0xffff_ffff and arm64.bitmask(@bitCast(v), false) != null,
            .bitmask64 => arm64.bitmask(@bitCast(v), true) != null,
            .mov32 => (Immediate{ .bitmask32 = {} }).fits(v) or (v >= -0x8000_0000 and v <= 0xffff_ffff and sixteen(@as(u32, @truncate(@as(u64, @bitCast(v)))), 0xffff_ffff)),
            .mov64 => (Immediate{ .bitmask64 = {} }).fits(v) or sixteen(@bitCast(v), ~@as(u64, 0)),
        };
    }
    fn sixteen(v: u64, all: u64) bool {
        for ([2]u64{ v, ~v & all }) |x| for (0..4) |k| {
            if (x & ~(@as(u64, 0xffff) << @intCast(k * 16)) == 0) return true;
        };
        return false;
    }
};
pub const Alternative = struct {
    registers: Registers = .{},
    memory: bool = false,
    immediate: ?Immediate = null,
    /// A constant address.
    symbol: bool = false,
    /// PowerPC: one of the 32 registers for vectors of 16 bytes.
    wide: bool = false,
    /// Registers for vectors that have no bit in `registers`: all of RISC-V's, v16 to v31 of z/Architecture.
    beside: u32 = 0,
    /// `?` and `!`: better not.
    cost: u8 = 0,
};
pub const Constraint = struct {
    output: bool = false,
    inout: bool = false,
    early_clobber: bool = false,
    commutative: bool = false,
    /// The same place as this operand.
    tied: ?u8 = null,
    /// `=@ccz`: the condition; the output is 0 or 1.
    flag: []const u8 = "",
    /// `{cr3}`: a register that has no bit in `Registers`.
    named: []const u8 = "",
    buffer: [8]Alternative = @splat(.{}),
    count: u8 = 1,

    pub fn alternatives(c: *const Constraint) []const Alternative {
        return c.buffer[0..c.count];
    }
};

pub fn parse(text: []const u8, arch: Arch, diag: *Diag) Error!Constraint {
    var c: Constraint = .{};
    var i: usize = 0;
    var a = &c.buffer[0];
    while (i < text.len) : (i += 1) switch (text[i]) {
        ' ', '\t' => {},
        '=' => c.output = true,
        '+' => {
            c.output = true;
            c.inout = true;
        },
        '&' => c.early_clobber = true,
        '%' => c.commutative = true,
        '*' => i += 1, // The next letter counts only for a choice of register.
        '?' => a.cost +|= 1,
        '!' => a.cost +|= 100,
        '^', '$' => a.cost +|= 1,
        '#' => while (i + 1 < text.len and text[i + 1] != ',') {
            i += 1;
        },
        ',' => {
            if (c.count == c.buffer.len) return fail(diag, "too many alternatives in '{s}'", .{text});
            a = &c.buffer[c.count];
            c.count += 1;
        },
        '0'...'9' => {
            var n: u32 = 0;
            while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) n = n * 10 + (text[i] - '0');
            i -= 1;
            if (n > 99) return fail(diag, "'{s}' names no operand", .{text});
            c.tied = @intCast(n);
        },
        '{' => {
            const end = std.mem.indexOfScalarPos(u8, text, i, '}') orelse return fail(diag, "missing '}}' in '{s}'", .{text});
            const name = text[i + 1 .. end];
            i = end;
            if (std.mem.startsWith(u8, name, "@cc")) c.flag = name[3..] else if (byName(name, arch)) |r| merge(&a.registers, r) else c.named = name;
        },
        '@' => {
            if (!std.mem.startsWith(u8, text[i..], "@cc") or text.len == i + 3) return fail(diag, "unknown constraint '{s}'", .{text});
            c.flag = text[i + 3 ..];
            i = text.len;
        },
        'm', 'o', 'V', '<', '>' => a.memory = true,
        'i' => {
            a.immediate = .any;
            a.symbol = true;
        },
        's' => a.symbol = true,
        'n', 'E', 'F' => a.immediate = .any,
        'g', 'X' => {
            merge(&a.registers, .{ .general = allGeneral(arch) });
            a.memory = true;
            a.immediate = .any;
            a.symbol = true;
        },
        'r' => merge(&a.registers, .{ .general = allGeneral(arch) }),
        'p' => merge(&a.registers, .{ .general = allGeneral(arch) }),
        else => {
            const used: usize = switch (arch) {
                .x86_64, .x86 => x86(a, text[i..], arch == .x86_64),
                .aarch64 => armLetter(a, text[i..]),
                .riscv64, .riscv32 => riscvLetter(a, text[i..]),
                .s390x => zLetter(a, text[i..]),
                .mips, .mipsel, .mips64, .mips64el => mipsLetter(a, text[i..]),
                .loongarch64, .loongarch32 => loongarchLetter(a, text[i..]),
                .arm, .thumb => arm32Letter(a, text[i..], arch == .thumb),
                .powerpc64, .powerpc64le, .powerpc, .powerpcle => ppcLetter(a, text[i..]),
                .sparc64, .sparc => sparcLetter(a, text[i..]),
                .avr => avrLetter(a, text[i..]),
                .m68k => m68kLetter(a, text[i..]),
                // The lower half of a register: `w1`.
                .bpfel, .bpfeb => if (text[i] == 'w') blk: {
                    a.registers.general |= allGeneral(arch);
                    break :blk 1;
                } else 0,
                .wasm32, .wasm64 => 0,
            };
            if (used == 0) return fail(diag, "unknown constraint '{s}'", .{text});
            i += used - 1;
        },
    };
    return c;
}
fn fail(diag: *Diag, comptime fmt: []const u8, args: anytype) Error {
    diag.set(1, fmt, args);
    return error.Invalid;
}
fn merge(to: *Registers, r: Registers) void {
    to.general |= r.general;
    to.vector |= r.vector;
    to.x87 |= r.x87;
    to.mmx |= r.mmx;
    to.mask |= r.mask;
}
fn range(min: i64, max: i64) Immediate {
    return .{ .range = .{ .min = min, .max = max } };
}

/// Without the stack pointer, and without what the system keeps for itself.
fn allGeneral(arch: Arch) u32 {
    return switch (arch) {
        .x86_64 => 0xffef,
        .x86 => 0xef,
        .aarch64 => 0x7fff_ffff,
        // zero, sp, gp and tp
        .riscv64, .riscv32 => 0xffff_ffe2,
        // r0 is no base of an address, r15 the stack pointer.
        .s390x => 0x7ffe,
        // $0, $at, $26 to $29 have their uses.
        .mips, .mipsel, .mips64, .mips64el => 0xc3ff_fffc,
        // zero, tp, sp and r21
        .loongarch64, .loongarch32 => 0xffdf_fff2,
        // Without sp and pc.
        .arm, .thumb => 0x5fff,
        // r1, r2 and r13 have a purpose of their own.
        .powerpc64, .powerpc64le, .powerpc, .powerpcle => 0xffff_dff9,
        // Not %g0, what an address takes on the way (%g1, %g5), what the system has, the
        // stack, frames and ways back.
        .sparc64, .sparc => sparc_general,
        // r0 and r1 are the compiler's own, r28 and r29 may be the frame.
        .avr => 0xcfff_fffc,
        // Not d1 and a1, which the compiler needs on the way, the frame and the stack.
        .m68k => m68k_general,
        // r0 is where the compiler works, r10 the frame.
        .bpfel, .bpfeb => 0x3fe,
        // Locals: as many as there are operands.
        .wasm32, .wasm64 => 0xffff_ffff,
    };
}

/// How many letters were read; 0: unknown.
fn x86(a: *Alternative, t: []const u8, long: bool) usize {
    const r = &a.registers;
    switch (t[0]) {
        'q', 'R', 'l' => r.general |= if (t[0] == 'q' and !long) 0x0f else if (t[0] == 'R') 0xef else allGeneral(if (long) .x86_64 else .x86),
        'Q' => r.general |= 0x0f,
        'a' => r.general |= 1,
        'c' => r.general |= 2,
        'd' => r.general |= 4,
        'b' => r.general |= 8,
        'S' => r.general |= 0x40,
        'D' => r.general |= 0x80,
        // Two registers when the value needs them.
        'A' => r.general |= 5,
        'U' => r.general |= if (long) 0x0fc7 else 0x07,
        'x' => r.vector |= if (long) 0xffff else 0xff,
        'v' => r.vector |= if (long) 0xffff_ffff else 0xff,
        'y' => r.mmx |= 0xff,
        'f' => r.x87 |= 0xff,
        't' => r.x87 |= 1,
        'u' => r.x87 |= 2,
        'k' => r.mask |= 0xff,
        'I' => a.immediate = range(0, 31),
        'J' => a.immediate = range(0, 63),
        'K' => a.immediate = range(-128, 127),
        'L' => a.immediate = .zero_extension,
        'M' => a.immediate = range(0, 3),
        'N' => a.immediate = range(0, 255),
        'O' => a.immediate = range(0, 127),
        'G', 'C' => a.immediate = null,
        'e' => {
            a.immediate = range(-0x8000_0000, 0x7fff_ffff);
            a.symbol = true;
        },
        'Z' => {
            a.immediate = range(0, 0xffff_ffff);
            a.symbol = true;
        },
        'Y' => {
            if (t.len < 2) return 0;
            switch (t[1]) {
                'k' => r.mask |= 0xfe,
                'z' => r.vector |= 1,
                'm' => r.mmx |= 0xff,
                'i', '2', 't' => r.vector |= if (long) 0xffff else 0xff,
                else => return 0,
            }
            return 2;
        },
        'W' => {
            if (t.len < 2) return 0;
            switch (t[1]) {
                's' => a.symbol = true,
                'z' => a.immediate = range(0, 0xffff_ffff),
                else => return 0,
            }
            return 2;
        },
        else => return 0,
    }
    return 1;
}
fn armLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        'k' => a.registers.general |= 0x8000_0000,
        'w' => a.registers.vector |= 0xffff_ffff,
        'x' => a.registers.vector |= 0xffff,
        'y' => a.registers.vector |= 0xff,
        'Q' => a.memory = true,
        'S' => a.symbol = true,
        'I' => a.immediate = .add,
        'J' => a.immediate = .add_negative,
        'K' => a.immediate = .bitmask32,
        'L' => a.immediate = .bitmask64,
        'M' => a.immediate = .mov32,
        'N' => a.immediate = .mov64,
        'Y', 'Z', 'z' => a.immediate = range(0, 0),
        'U' => {
            // Addresses of a certain form, and pieces of addresses.
            if (std.mem.startsWith(u8, t, "Ush")) {
                a.symbol = true;
                return 3;
            }
            const memories = [_][]const u8{ "Ump", "Uml", "Uma", "Umn", "Utf", "Utv", "Uty", "Utr" };
            for (memories) |m| if (std.mem.startsWith(u8, t, m)) {
                a.memory = true;
                return 3;
            };
            return 0;
        },
        else => return 0,
    }
    return 1;
}
fn arm32Letter(a: *Alternative, t: []const u8, thumb: bool) usize {
    switch (t[0]) {
        'l' => a.registers.general |= if (thumb) 0xff else 0x5fff,
        'h' => a.registers.general |= 0x5f00,
        'k' => a.registers.general |= 0x2000,
        'w' => a.registers.vector |= 0xffff_ffff,
        't' => a.registers.vector |= 0xffff,
        'x' => a.registers.vector |= 0xff,
        'Q' => a.memory = true,
        'S' => a.symbol = true,
        'I' => a.immediate = if (thumb) .pattern else .turned,
        'J' => a.immediate = if (thumb) range(-255, 255) else range(-4095, 4095),
        'K' => a.immediate = if (thumb) .pattern_not else .turned_not,
        'L' => a.immediate = if (thumb) .pattern_negative else .turned_negative,
        'M' => a.immediate = range(0, 32),
        'N' => a.immediate = range(0, 31),
        'j' => a.immediate = range(0, 65535),
        'G' => a.immediate = null,
        'U' => {
            // Addresses of a certain form: Uv, Uy, Uq, Ut, Un, Um, Us
            if (t.len < 2 or std.mem.indexOfScalar(u8, "vyqtnms", t[1]) == null) return 0;
            a.memory = true;
            return 2;
        },
        else => return 0,
    }
    return 1;
}
fn riscvLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        'f' => a.registers.vector |= 0xffff_ffff,
        'A' => a.memory = true,
        'v' => {
            // A register for vectors: any one, not v0, or v0 as the mask.
            if (t.len < 2) return 0;
            a.beside |= switch (t[1]) {
                'r' => 0xffff_ffff,
                'd' => 0xffff_fffe,
                'm' => 1,
                else => return 0,
            };
            return 2;
        },
        // An even register and the next one.
        'R' => a.registers.general |= 0xffff_ffe2,
        'c' => {
            // Those that the short instructions know.
            if (t.len < 2) return 0;
            switch (t[1]) {
                'r', 'R' => a.registers.general |= 0xff00,
                'f' => a.registers.vector |= 0xff00,
                else => return 0,
            }
            return 2;
        },
        'S' => a.symbol = true,
        'I' => a.immediate = range(-2048, 2047),
        'J' => a.immediate = range(0, 0),
        'K' => a.immediate = range(0, 31),
        else => return 0,
    }
    return 1;
}
fn loongarchLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        'f' => a.registers.vector |= 0xffff_ffff,
        'I' => a.immediate = range(-2048, 2047),
        'J' => a.immediate = range(0, 0),
        'K' => a.immediate = range(0, 4095),
        'l' => a.immediate = range(-32768, 32767),
        'k' => a.memory = true,
        'Z' => {
            // An address with an offset of 16 bits, or without one.
            if (t.len < 2 or (t[1] != 'C' and t[1] != 'B')) return 0;
            a.memory = true;
            return 2;
        },
        else => return 0,
    }
    return 1;
}

fn mipsLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        'd', 'y' => a.registers.general |= 0xc3ff_fffc,
        'c' => a.registers.general |= 1 << 25,
        'v' => a.registers.general |= 1 << 3,
        'f' => a.registers.vector |= 0xffff_ffff,
        'R' => a.memory = true,
        'I' => a.immediate = range(-0x8000, 0x7fff),
        'J' => a.immediate = range(0, 0),
        'K' => a.immediate = range(0, 0xffff),
        'N' => a.immediate = range(-0xffff, -1),
        'O' => a.immediate = range(-0x4000, 0x3fff),
        'P' => a.immediate = range(1, 0xffff),
        'Z' => {
            // ZC: an address for `ll` and `sc`.
            if (t.len < 2 or t[1] != 'C') return 0;
            a.memory = true;
            return 2;
        },
        else => return 0,
    }
    return 1;
}

const sparc_general = 0x3fff_3f1c;
fn sparcLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        // Of bit n the register is %f(2n), or for 32 bits %f(2n+1).
        'f', 'e' => a.registers.vector |= 0x7fff,
        'h' => a.registers.general |= sparc_general,
        'I' => a.immediate = range(-4096, 4095),
        'J' => a.immediate = range(0, 0),
        'L' => a.immediate = range(-1024, 1023),
        'M' => a.immediate = range(-512, 511),
        'O' => a.immediate = range(4096, 4096),
        'P' => a.immediate = range(-1, -1),
        'T' => a.memory = true,
        else => return 0,
    }
    return 1;
}
fn avrLetter(a: *Alternative, t: []const u8) usize {
    const r = &a.registers.general;
    switch (t[0]) {
        'l' => r.* |= 0x0000_fffc,
        'd' => r.* |= 0xcfff_0000,
        'a' => r.* |= 0x00ff_0000,
        // Pointers: the lower register of each pair stands for it.
        'e' => r.* |= 0x5400_0000,
        'b' => r.* |= 0x5000_0000,
        'x' => r.* |= 0x0400_0000,
        'y' => r.* |= 0x1000_0000,
        'z' => r.* |= 0x4000_0000,
        'w' => r.* |= 0x4500_0000,
        't' => r.* |= 1,
        'Q' => a.memory = true,
        'I' => a.immediate = range(0, 63),
        'J' => a.immediate = range(-63, 0),
        'K' => a.immediate = range(2, 2),
        'L' => a.immediate = range(0, 0),
        'M' => a.immediate = range(0, 255),
        'N' => a.immediate = range(-1, -1),
        'P' => a.immediate = range(1, 1),
        'R' => a.immediate = range(-6, 5),
        else => return 0,
    }
    return 1;
}
const m68k_general = 0x3dfd;
fn m68kLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        'd' => a.registers.general |= m68k_general & 0xff,
        'a' => a.registers.general |= m68k_general & 0xff00,
        // Not fp1, as above.
        'f' => a.registers.vector |= 0xfd,
        'Q', 'U' => a.memory = true,
        'I' => a.immediate = range(1, 8),
        'J' => a.immediate = range(-0x8000, 0x7fff),
        'L' => a.immediate = range(-8, -1),
        'N' => a.immediate = range(24, 31),
        'O' => a.immediate = range(16, 16),
        'P' => a.immediate = range(8, 15),
        else => return 0,
    }
    return 1;
}
fn zLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        'a' => a.registers.general |= 0x7ffe,
        'd' => a.registers.general |= 0x7fff,
        'f' => a.registers.vector |= 0xffff,
        // The first half of them has the registers for floats in it.
        'v' => {
            a.registers.vector |= 0xffff;
            a.beside |= 0xffff_0000;
        },
        'Q', 'R', 'S', 'T' => a.memory = true,
        'I' => a.immediate = range(0, 255),
        'J' => a.immediate = range(0, 4095),
        'K' => a.immediate = range(-0x8000, 0x7fff),
        'L' => a.immediate = range(-0x8_0000, 0x7_ffff),
        'M' => a.immediate = range(0x7fff_ffff, 0x7fff_ffff),
        else => return 0,
    }
    return 1;
}

fn ppcLetter(a: *Alternative, t: []const u8) usize {
    switch (t[0]) {
        // As a base register 0 means nothing.
        'b' => a.registers.general |= 0xffff_dff8,
        'f', 'd' => a.registers.vector |= 0xffff_ffff,
        'v' => a.wide = true,
        'w' => {
            // Any register of VSX: those for floats are the first half of them.
            if (t.len < 2 or std.mem.indexOfScalar(u8, "adfsw", t[1]) == null) return 0;
            a.wide = true;
            a.registers.vector |= 0xffff_ffff;
            return 2;
        },
        'Q', 'Y' => a.memory = true,
        'Z' => a.memory = true,
        'L' => a.immediate = null,
        'I' => a.immediate = range(-0x8000, 0x7fff),
        'K' => a.immediate = range(0, 0xffff),
        'M' => a.immediate = range(32, 63),
        'O' => a.immediate = range(0, 0),
        'P' => a.immediate = range(-0x7fff, 0x8000),
        else => return 0,
    }
    return 1;
}

/// The bit of a register, or null when it is not one that holds operands.
pub fn byName(name: []const u8, arch: Arch) ?Registers {
    switch (arch) {
        .x86_64, .x86 => {
            if (inline_asm.x86Reg(name)) |r| switch (r.family) {
                .general => return .{ .general = @as(u32, 1) << @intCast(r.num & 31) },
                .vector => return .{ .vector = @as(u32, 1) << @intCast(r.num & 31) },
                .other => {},
            };
            if (eql(u8, name, "st")) return .{ .x87 = 1 };
            if (name.len == 5 and std.mem.startsWith(u8, name, "st(") and name[3] >= '0' and name[3] <= '7') return .{ .x87 = @as(u8, 1) << @intCast(name[3] - '0') };
            if (name.len == 3 and std.mem.startsWith(u8, name, "mm") and name[2] >= '0' and name[2] <= '7') return .{ .mmx = @as(u8, 1) << @intCast(name[2] - '0') };
            if (name.len == 2 and name[0] == 'k' and name[1] >= '0' and name[1] <= '7') return .{ .mask = @as(u8, 1) << @intCast(name[1] - '0') };
            // The upper byte belongs to its register.
            const upper = [_][]const u8{ "ah", "ch", "dh", "bh" };
            for (upper, 0..) |u, i| if (eql(u8, u, name)) return .{ .general = @as(u32, 1) << @intCast(i) };
            return null;
        },
        .aarch64 => {
            if (eql(u8, name, "lr")) return .{ .general = 1 << 30 };
            if (eql(u8, name, "fp")) return .{ .general = 1 << 29 };
            if (eql(u8, name, "sp") or eql(u8, name, "wsp")) return .{ .general = 1 << 31 };
            if (name.len < 2 or name.len > 3) return null;
            const n = std.fmt.parseInt(u5, name[1..], 10) catch return null;
            return switch (name[0]) {
                'x', 'w', 'r' => if (n == 31) null else .{ .general = @as(u32, 1) << n },
                'v', 'q', 'd', 's', 'h', 'b' => .{ .vector = @as(u32, 1) << n },
                else => null,
            };
        },
        .riscv64, .riscv32 => {
            const n = @import("riscv.sig").dwarf(name) orelse return null;
            if (n > 63) return null;
            const bit = @as(u32, 1) << @intCast(n & 31);
            return if (n < 32) .{ .general = bit } else .{ .vector = bit };
        },
        .mips, .mipsel, .mips64, .mips64el => {
            const n = @import("mips.sig").register(name, arch.is64()) orelse return null;
            const bit = @as(u32, 1) << @intCast(n & 31);
            return if (n < 32) .{ .general = bit } else .{ .vector = bit };
        },
        .powerpc64, .powerpc64le, .powerpc, .powerpcle => {
            const n = @import("powerpc.sig").register(name) orelse return null;
            const bit = @as(u32, 1) << @intCast(n & 31);
            return if (n < 32) .{ .general = bit } else .{ .vector = bit };
        },
        .s390x => {
            const n = @import("s390x.sig").register(name) orelse return null;
            const bit = @as(u32, 1) << @intCast(n);
            return switch (name[0]) {
                'r' => .{ .general = bit },
                'f' => .{ .vector = bit },
                else => null,
            };
        },
        .loongarch64, .loongarch32 => {
            const n = @import("loongarch.sig").dwarf(name) orelse return null;
            const bit = @as(u32, 1) << @intCast(n & 31);
            return if (n < 32) .{ .general = bit } else .{ .vector = bit };
        },
        .arm, .thumb => {
            const n = arm32.plain(name) orelse return null;
            const bit = @as(u32, 1) << @intCast(n & 31);
            return if (n < 16) .{ .general = bit } else .{ .vector = bit };
        },
        .avr => {
            const s = @import("avr.sig");
            const n = s.register(name) orelse s.pointer(name) orelse return null;
            return .{ .general = @as(u32, 1) << @intCast(n) };
        },
        .bpfel, .bpfeb => {
            const n = @import("bpf.sig").register(name) orelse return null;
            return .{ .general = @as(u32, 1) << @intCast(n) };
        },
        .m68k => {
            const n = @import("m68k.sig").register(name) orelse return null;
            const bit = @as(u32, 1) << @intCast(n & 15);
            return if (n < 16) .{ .general = bit } else .{ .vector = bit };
        },
        .wasm32, .wasm64 => return null,
        .sparc64, .sparc => {
            const s = @import("sparc64.sig");
            if (s.general(name)) |n| return .{ .general = @as(u32, 1) << @intCast(n) };
            return .{ .vector = @as(u32, 1) << @intCast((s.float(name) orelse return null) / 2) };
        },
    }
}

// -------------------------------------------------------------------- places

pub const Request = struct {
    constraint: *const Constraint,
    /// A number that is known.
    imm: ?i64 = null,
    /// A constant address.
    symbol: bool = false,
    /// It has an address already, so `m` costs nothing.
    in_memory: bool = false,
};
pub const Choice = union(enum) {
    /// `kind` and number.
    register: struct { kind: enum { general, vector, x87, mmx, mask }, num: u8 },
    /// Its address, for which the compiler needs a register of its own.
    memory,
    immediate,
    symbol,
    /// The condition of `constraint.flag`.
    flag,
    /// The register of `constraint.named`.
    named,
};

/// Gives every operand its place, in `out`; outputs come first. `reserved` and `clobbers` stay
/// free. An input may have the register of an output that is not marked as early clobber.
pub fn place(requests: []const Request, clobbers: []const []const u8, reserved: Registers, arch: Arch, out: []Choice, diag: *Diag) Error!void {
    if (out.len < requests.len) return error.NoSpace;
    var in = reserved;
    for (clobbers) |c| if (byName(c, arch)) |r| merge(&in, r);
    var written = in;
    // Those with one possible register first, so that no other takes it; those that share a
    // place before the ones that may choose.
    for (0..4) |round| for (requests, 0..) |*q, i| {
        const c = q.constraint;
        const turn: usize = if (c.tied != null) 2 else if (single(c)) 0 else if (c.output) 1 else 3;
        if (turn != round) continue;
        if (c.flag.len > 0) {
            out[i] = .flag;
            continue;
        }
        if (c.named.len > 0) {
            out[i] = .named;
            continue;
        }
        if (c.tied) |t| {
            if (t >= requests.len or !requests[t].constraint.output or requests[t].constraint.tied != null) return fail(diag, "operand {d} cannot share the place of operand {d}", .{ i, t });
            out[i] = out[t];
            if (bitOf(out[t])) |r| {
                if (overlap(in, r)) return fail(diag, "operand {d} needs a register that another operand has", .{i});
                merge(&in, r);
            }
            continue;
        }
        const input = !c.output or c.inout or c.early_clobber;
        out[i] = try choose(q, c, i, input, &in, &written, diag);
    };
}
fn single(c: *const Constraint) bool {
    const r = c.buffer[0].registers;
    return c.count == 1 and @as(u32, @popCount(r.general)) + @popCount(r.vector) + @popCount(r.x87) + @popCount(r.mmx) + @popCount(r.mask) == 1;
}
fn overlap(a: Registers, b: Registers) bool {
    return (a.general & b.general) | (a.vector & b.vector) != 0 or (a.x87 & b.x87) | (a.mmx & b.mmx) | (a.mask & b.mask) != 0;
}
fn bitOf(c: Choice) ?Registers {
    const r = switch (c) {
        .register => |r| r,
        else => return null,
    };
    const bit = @as(u32, 1) << @intCast(r.num);
    return switch (r.kind) {
        .general => .{ .general = bit },
        .vector => .{ .vector = bit },
        .x87 => .{ .x87 = @truncate(bit) },
        .mmx => .{ .mmx = @truncate(bit) },
        .mask => .{ .mask = @truncate(bit) },
    };
}
fn choose(q: *const Request, c: *const Constraint, i: usize, input: bool, in: *Registers, written: *Registers, diag: *Diag) Error!Choice {
    // A number, memory that is there already, a register, memory; the cheapest alternative first.
    for (0..4) |step| for (0..3) |cost| for (c.alternatives()) |*a| {
        if (@as(usize, if (a.cost == 0) 0 else if (a.cost < 100) 1 else 2) != cost) continue;
        switch (step) {
            0 => {
                if (c.output) continue;
                if (q.imm) |v| if (a.immediate) |x| if (x.fits(v)) return .immediate;
                if (q.symbol and a.symbol) return .symbol;
            },
            1 => if (a.memory and q.in_memory) return .memory,
            2 => {
                var busy: Registers = .{};
                if (input) busy = in.*;
                if (c.output) merge(&busy, written.*);
                const r = a.registers;
                const found: Choice = if (r.general & ~busy.general != 0)
                    .{ .register = .{ .kind = .general, .num = @ctz(r.general & ~busy.general) } }
                else if (r.vector & ~busy.vector != 0)
                    .{ .register = .{ .kind = .vector, .num = @ctz(r.vector & ~busy.vector) } }
                else if (r.x87 & ~busy.x87 != 0)
                    .{ .register = .{ .kind = .x87, .num = @ctz(r.x87 & ~busy.x87) } }
                else if (r.mmx & ~busy.mmx != 0)
                    .{ .register = .{ .kind = .mmx, .num = @ctz(r.mmx & ~busy.mmx) } }
                else if (r.mask & ~busy.mask != 0)
                    .{ .register = .{ .kind = .mask, .num = @ctz(r.mask & ~busy.mask) } }
                else
                    continue;
                const bit = bitOf(found).?;
                if (input) merge(in, bit);
                if (c.output) merge(written, bit);
                return found;
            },
            else => if (a.memory) return .memory,
        }
    };
    return fail(diag, "no place is left for operand {d}", .{i});
}

const testing = std.testing;

test "letters" {
    var diag: Diag = .{};
    const a = try parse("=&r,m", .x86_64, &diag);
    try testing.expect(a.output and !a.inout and a.early_clobber);
    try testing.expectEqual(@as(u8, 2), a.count);
    try testing.expectEqual(@as(u32, 0xffef), a.buffer[0].registers.general);
    try testing.expect(a.buffer[1].memory and !a.buffer[0].memory);
    const b = try parse("0", .x86_64, &diag);
    try testing.expectEqual(@as(?u8, 0), b.tied);
    const c = try parse("{rdi}", .x86_64, &diag);
    try testing.expectEqual(@as(u32, 0x80), c.buffer[0].registers.general);
    const d = try parse("+Ir", .x86_64, &diag);
    try testing.expect(d.inout and d.buffer[0].immediate.?.fits(31) and !d.buffer[0].immediate.?.fits(32));
    try testing.expectEqualStrings("nz", (try parse("=@ccnz", .x86_64, &diag)).flag);
    try testing.expectEqualStrings("cr3", (try parse("={cr3}", .x86_64, &diag)).named);
    const e = try parse("L", .aarch64, &diag);
    try testing.expect(e.buffer[0].immediate.?.fits(0xff00) and !e.buffer[0].immediate.?.fits(0x1234_5678));
    try testing.expect((try parse("Ump", .aarch64, &diag)).buffer[0].memory);
    const f = try parse("rI", .arm, &diag);
    try testing.expectEqual(@as(u32, 0x5fff), f.buffer[0].registers.general);
    try testing.expect(f.buffer[0].immediate.?.fits(0xff00_0000) and !f.buffer[0].immediate.?.fits(0xff00ff));
    try testing.expect((try parse("I", .thumb, &diag)).buffer[0].immediate.?.fits(0xff00ff));
    try testing.expectEqual(@as(u32, 1 << 7), (try parse("{r7}", .thumb, &diag)).buffer[0].registers.general);
    try testing.expectEqual(@as(u32, 1 << 9), (try parse("{d9}", .arm, &diag)).buffer[0].registers.vector);
    try testing.expectEqual(@as(u32, 1), (try parse("vm", .riscv64, &diag)).buffer[0].beside);
    try testing.expectEqual(@as(u32, 0xffff_0000), (try parse("=v", .s390x, &diag)).buffer[0].beside);
    try testing.expectError(error.Invalid, parse("v", .riscv64, &diag));
    try testing.expectError(error.Invalid, parse("h", .x86_64, &diag));
    try testing.expectError(error.Invalid, parse("{rax", .x86_64, &diag));
}

test "places" {
    var diag: Diag = .{};
    const out = try parse("=a", .x86_64, &diag);
    const any = try parse("=&r", .x86_64, &diag);
    const same = try parse("0", .x86_64, &diag);
    const r = try parse("ri", .x86_64, &diag);
    var got: [5]Choice = undefined;
    try place(&.{ .{ .constraint = &out }, .{ .constraint = &any }, .{ .constraint = &same }, .{ .constraint = &r }, .{ .constraint = &r, .imm = 7 } }, &.{ "rcx", "memory", "cc" }, .{ .general = 1 << 4 }, .x86_64, &got, &diag);
    try testing.expectEqual(@as(u8, 0), got[0].register.num);
    try testing.expectEqual(@as(u8, 2), got[1].register.num);
    try testing.expectEqual(@as(u8, 0), got[2].register.num);
    try testing.expect(got[3].register.num != 0 or got[2].register.num != 0);
    try testing.expect(got[3].register.num != 2 and got[3].register.num != 1);
    try testing.expectEqual(Choice.immediate, got[4]);
}
