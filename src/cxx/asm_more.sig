//! @zpm/cxx: what `asm` statements have to know of the processors besides x86-64 and ARM64: the
//! names of their registers, which an operand may be given, and what the letters of a constraint
//! mean there (src/assembler/constraints.sig knows those). As in cfront/inline_asm.sig in Sig.

const std = @import("std");
const opt = @import("opt");
const assembler = @import("assembler");
const target = @import("target.sig");

const constraints = assembler.constraints;
const Arch = target.Target.Arch;
const Loc = opt.ir.Loc;
const eql = std.mem.eql;

pub const Immediate = constraints.Immediate;

/// The assembler's name for the processor.
pub fn archOf(a: Arch) ?assembler.Arch {
    return switch (a) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .x86 => .x86,
        .arm => .arm,
        .thumb => .thumb,
        .riscv64 => .riscv64,
        .riscv32 => .riscv32,
        .loongarch64 => .loongarch64,
        .mips => .mips,
        .mipsel => .mipsel,
        .mips64 => .mips64,
        .mips64el => .mips64el,
        .powerpc => .powerpc,
        .powerpc64 => .powerpc64,
        .powerpc64le => .powerpc64le,
        .s390x => .s390x,
        .sparc => .sparc,
        .sparc64 => .sparc64,
        .m68k => .m68k,
        .wasm32 => .wasm32,
        .wasm64 => .wasm64,
        .avr => .avr,
        .bpfel => .bpfel,
        .bpfeb => .bpfeb,
    };
}

/// The processors that `letters`, `general` and the texts below know.
pub fn isKnown(a: Arch) bool {
    return switch (a) {
        .x86_64, .aarch64 => false,
        else => true,
    };
}

const x86_names = [_][]const u8{ "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi" };

/// The register as an operand has it. `buf` has the text.
pub fn regName(a: Arch, loc: u32, buf: *[8]u8) error{Unsupported}![]const u8 {
    const x: Loc = @bitCast(loc);
    const gp = x.kind == .gp;
    return switch (a) {
        .x86 => if (gp) (if (x.n < 8) x86_names[x.n] else error.Unsupported) else print(buf, "xmm{d}", .{x.n}),
        .arm, .thumb => print(buf, "{c}{d}", .{ @as(u8, if (gp) 'r' else 'd'), x.n }),
        .riscv64, .riscv32 => print(buf, "{c}{d}", .{ @as(u8, if (gp) 'x' else 'f'), x.n }),
        .loongarch64 => print(buf, "${c}{d}", .{ @as(u8, if (gp) 'r' else 'f'), x.n }),
        .mips, .mipsel, .mips64, .mips64el => if (gp) print(buf, "${d}", .{x.n}) else print(buf, "$f{d}", .{x.n}),
        // A plain number: the instruction says which kind.
        .powerpc, .powerpc64, .powerpc64le => print(buf, "{d}", .{x.n}),
        .s390x => print(buf, "{c}{d}", .{ @as(u8, if (gp) 'r' else 'f'), x.n }),
        // The even number of a double.
        .sparc, .sparc64 => if (!gp) print(buf, "f{d}", .{2 * x.n}) else if (x.n < 32) print(buf, "{c}{d}", .{ "goli"[x.n / 8], x.n % 8 }) else error.Unsupported,
        .m68k => if (!gp) print(buf, "fp{d}", .{x.n}) else if (x.n == 15) "sp" else print(buf, "{c}{d}", .{ @as(u8, if (x.n < 8) 'd' else 'a'), x.n % 8 }),
        .avr, .bpfel, .bpfeb => if (gp) print(buf, "r{d}", .{x.n}) else error.Unsupported,
        else => error.Unsupported,
    };
}
/// The same for a value of `size` bytes: on SPARC a small float is the second half of the register.
pub fn sizedName(a: Arch, loc: u32, size: u32, buf: *[8]u8) error{Unsupported}![]const u8 {
    const x: Loc = @bitCast(loc);
    if ((a == .sparc or a == .sparc64) and x.kind == .sse and size == 4) return print(buf, "f{d}", .{2 * x.n + 1});
    return regName(a, loc, buf);
}
fn print(buf: *[8]u8, comptime fmt: []const u8, args: anytype) error{Unsupported}![]const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch error.Unsupported;
}

/// `size` bytes of a register, or all of it if that is no float, to memory whose address is in
/// another; or null where nobody knows how.
pub fn storeText(a: Arch, loc: u32, size: u32, to: u32, buf: *[160]u8) error{Unsupported}![]const u8 {
    const vec = @as(Loc, @bitCast(loc)).kind != .gp;
    const small = size == 4;
    if (a == .avr) {
        // As many registers as there are bytes, and the address is in Z.
        const n = @as(Loc, @bitCast(loc)).n;
        var w: std.Io.Writer = .fixed(buf);
        for (0..size) |k| w.print("\tstd Z+{d}, r{d}\n", .{ k, n + k }) catch return error.Unsupported;
        return w.buffered();
    }
    var names: [2][8]u8 = undefined;
    const from = try sizedName(a, loc, size, &names[0]);
    const p = try regName(a, to, &names[1]);
    return switch (a) {
        .x86 => std.fmt.bufPrint(buf, "\t{s} %{s}, (%{s})\n", .{ if (vec) "movups" else "movl", from, p }),
        .arm, .thumb => std.fmt.bufPrint(buf, "\t{s} {s}, [{s}]\n", .{ if (vec) "vstr" else "str", from, p }),
        .riscv64, .riscv32 => std.fmt.bufPrint(buf, "\t{s} {s}, 0({s})\n", .{ if (vec) (if (small) "fsw" else "fsd") else if (a == .riscv64) "sd" else "sw", from, p }),
        .loongarch64 => std.fmt.bufPrint(buf, "\t{s} {s}, {s}, 0\n", .{ if (vec) (if (small) "fst.s" else "fst.d") else "st.d", from, p }),
        .mips, .mipsel, .mips64, .mips64el => std.fmt.bufPrint(buf, "\t{s} {s}, 0({s})\n", .{ if (vec) (if (small) "swc1" else "sdc1") else if (a.word() == 8) "sd" else "sw", from, p }),
        .powerpc, .powerpc64, .powerpc64le => std.fmt.bufPrint(buf, "\t{s} {s}, 0({s})\n", .{ if (vec) (if (small) "stfs" else "stfd") else if (a.word() == 8) "std" else "stw", from, p }),
        .s390x => std.fmt.bufPrint(buf, "\t{s} %{s}, 0(%{s})\n", .{ if (vec) (if (small) "ste" else "std") else "stg", from, p }),
        .sparc, .sparc64 => std.fmt.bufPrint(buf, "\t{s} %{s}, [%{s}]\n", .{ if (vec) (if (small) "st" else "std") else if (a == .sparc) "st" else "stx", from, p }),
        .m68k => std.fmt.bufPrint(buf, "\t{s} %{s}, (%{s})\n", .{ if (!vec) "move.l" else if (small) "fmove.s" else "fmove.d", from, p }),
        .bpfel, .bpfeb => std.fmt.bufPrint(buf, "\t*(u64 *)({s} + 0) = {s}\n", .{ p, from }),
        else => return error.Unsupported,
    } catch error.Unsupported;
}

/// The registers that point at the frame and the stack.
pub fn pointers(a: Arch) struct { frame: u32, stack: u32 } {
    return switch (a) {
        .x86_64, .x86 => .{ .frame = 5, .stack = 4 },
        .aarch64 => .{ .frame = 29, .stack = 31 },
        .arm => .{ .frame = 11, .stack = 13 },
        .thumb => .{ .frame = 7, .stack = 13 },
        .riscv64, .riscv32 => .{ .frame = 8, .stack = 2 },
        .loongarch64 => .{ .frame = 22, .stack = 3 },
        .mips, .mipsel, .mips64, .mips64el => .{ .frame = 30, .stack = 29 },
        .powerpc, .powerpc64, .powerpc64le => .{ .frame = 31, .stack = 1 },
        .s390x => .{ .frame = 11, .stack = 15 },
        .sparc, .sparc64 => .{ .frame = 30, .stack = 14 },
        .m68k => .{ .frame = 14, .stack = 15 },
        .wasm32, .wasm64 => .{ .frame = 0, .stack = 0 },
        // The stack pointer is no register an operand could be in.
        .avr => .{ .frame = 28, .stack = 32 },
        .bpfel, .bpfeb => .{ .frame = 10, .stack = 32 },
    };
}

/// Registers the code generator changes between instructions: no value may be there when the text
/// of an `asm` begins or ends.
pub fn passing(a: Arch, loc: u32) bool {
    const x: Loc = @bitCast(loc);
    const n = x.n;
    if (x.kind == .gp) return switch (a) {
        .arm, .thumb => n == 12 or n == 14,
        .riscv64, .riscv32 => n == 1 or (n >= 5 and n <= 7),
        .loongarch64 => n == 1 or (n >= 18 and n <= 20),
        .mips, .mipsel, .mips64, .mips64el => n <= 1 or n == 15 or (n >= 24 and n <= 28) or n == 31,
        .powerpc, .powerpc64, .powerpc64le => n == 0 or n == 2 or (n >= 11 and n <= 13),
        .s390x => n <= 1 or n == 14,
        .sparc, .sparc64 => n == 1 or (n >= 5 and n <= 7) or n == 15,
        .m68k => n == 1 or n == 9,
        else => false,
    };
    return switch (a) {
        .x86 => n >= 6,
        .riscv64, .riscv32 => n >= 30,
        .loongarch64 => n == 22 or n == 23,
        .mips, .mipsel, .mips64, .mips64el => n == 8 or n == 10,
        .powerpc, .powerpc64, .powerpc64le => n == 0,
        .s390x => n == 1,
        .sparc, .sparc64 => n == 15,
        .m68k => n == 1,
        else => false,
    };
}

/// Registers an operand may be given where the constraint names none: not the stack and frame
/// pointers, and not those the code generator uses between instructions.
pub fn general(a: Arch) u32 {
    return switch (a) {
        .x86 => 0xcf,
        // Without r7, r8 and r11: pointers to the frame.
        .arm, .thumb => 0x067f,
        .riscv64, .riscv32 => 0xffff_fc00,
        .loongarch64 => 0xff03_fff0,
        .mips, .mipsel, .mips64, .mips64el => 0x007f_7ffc,
        .powerpc, .powerpc64, .powerpc64le => 0x5fff_c7f8,
        // Without r0, which is no address, and r10; without %l6 and %l7; without d1 and a1.
        .s390x => 0x33fc,
        .sparc, .sparc64 => 0x3f3f_3f1c,
        .m68k => 0x3dfd,
        // Without r0 and r1, and Y.
        .avr => 0xcfff_fffc,
        .bpfel, .bpfeb => 0x03fe,
        // Any local of the function.
        .wasm32, .wasm64 => 0xffff_ffff,
        else => 0,
    };
}
pub fn vectors(a: Arch) u32 {
    return switch (a) {
        .x86 => 0x3f,
        .arm, .thumb => 0xffff,
        .riscv64, .riscv32 => 0x3fff_ffff,
        .loongarch64 => 0xff3f_ffff,
        .mips, .mipsel => 0x5555_5055,
        .mips64, .mips64el => 0xffff_faff,
        .powerpc, .powerpc64, .powerpc64le => 0xffff_fffe,
        .s390x => 0xfffd,
        .sparc, .sparc64 => 0x7fff,
        .m68k => 0xfd,
        else => 0,
    };
}

pub const Named = union(enum) { loc: u32, nothing };

/// A register by any of its names, without the `%` in front.
pub fn named(a: Arch, name: []const u8) ?Named {
    for ([_][]const u8{ "vl", "vtype", "vxsat", "fflags", "frm", "fcsr" }) |x| if (eql(u8, name, x)) return .nothing;
    if (a == .loongarch64 and std.mem.startsWith(u8, name, "$fcc")) return .nothing;
    if (a.isMips()) {
        const rest = if (name.len > 0 and name[0] == '$') name[1..] else name;
        if (eql(u8, rest, "hi") or eql(u8, rest, "lo") or std.mem.startsWith(u8, rest, "fcc") or std.mem.startsWith(u8, rest, "ac")) return .nothing;
    }
    if (a.isPpc()) {
        for ([_][]const u8{ "cr0", "cr1", "cr5", "cr6", "cr7", "ctr", "lr", "xer", "ca", "fpscr", "vscr" }) |x| if (eql(u8, name, x)) return .nothing;
        // Of the vector registers only those that no function has to give back.
        if (name.len > 1 and name[0] == 'v') if (std.fmt.parseInt(u32, name[1..], 10)) |n| {
            return if (n < 20) .nothing else null;
        } else |_| {};
    }
    // The vector registers are the float registers and more behind them.
    if (a == .s390x and name.len > 1 and name[0] == 'v') {
        const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
        return if (n < 16) .{ .loc = Loc.sse(n) } else if (n < 32) .nothing else null;
    }
    if (a == .sparc or a == .sparc64) {
        for ([_][]const u8{ "icc", "xcc", "fcc0", "fcc1", "fcc2", "fcc3", "y", "asi", "gsr" }) |x| if (eql(u8, name, x)) return .nothing;
        // Those behind %f31 have no value in them.
        if (constraints.byName(name, .sparc64)) |x| if (x.vector >> 16 != 0) return .nothing;
    }
    if (a == .m68k and (eql(u8, name, "ccr") or eql(u8, name, "fpiar"))) return .nothing;
    if (a == .avr and eql(u8, name, "sreg")) return .nothing;
    if (a.isArm()) {
        if (eql(u8, name, "fp")) return .{ .loc = Loc.gp(11) };
        // Two single ones in each of the first 16 double ones.
        if (name.len > 1 and (name[0] == 's' or name[0] == 'd')) {
            const n = std.fmt.parseInt(u32, name[1..], 10) catch 99;
            if (n < 32 and name[0] == 's') return .{ .loc = Loc.sse(n / 2) };
            if (n >= 16 and n < 32) return .nothing;
        }
    }
    const own = archOf(a) orelse return null;
    var found = constraints.byName(name, own);
    if (found == null and a == .loongarch64 and name.len > 0 and name.len < 8 and name[0] != '$') {
        // LoongArch names them with a sign and without.
        var buf: [8]u8 = undefined;
        buf[0] = '$';
        @memcpy(buf[1..][0..name.len], name);
        found = constraints.byName(buf[0 .. name.len + 1], own);
    }
    const x = found orelse return null;
    if (x.general != 0) return .{ .loc = Loc.gp(@ctz(x.general)) };
    // Two registers for one double.
    if ((a == .mips or a == .mipsel) and x.vector != 0) return .{ .loc = Loc.sse(@ctz(x.vector) & ~@as(u32, 1)) };
    if (x.vector != 0) return .{ .loc = Loc.sse(@ctz(x.vector)) };
    // No value stays on the x87 stack between two steps of a function.
    return .nothing;
}

/// What the first alternative of a constraint allows.
pub const Letters = struct {
    gp: u32,
    sse: u32,
    mem: bool,
    imm: bool,
    form: Immediate,
    lo: i64 = std.math.minInt(i64),
    hi: i64 = std.math.maxInt(i64),
    both: bool,
    tied: ?u32,
    /// BPF: the lower half of a register, which has a name of its own.
    half: bool = false,
};
/// Or null for one that is not supported.
pub fn letters(a: Arch, text: []const u8) ?Letters {
    const own = archOf(a) orelse return null;
    // edx:eax
    if (a == .x86 and std.mem.findScalar(u8, text, 'A') != null) return null;
    var diag: assembler.Diag = .{};
    const c = constraints.parse(text, own, &diag) catch return null;
    if (c.flag.len != 0 or c.named.len != 0) return null;
    const x = c.alternatives()[0];
    const r = x.registers;
    if (r.mmx != 0 or r.mask != 0 or r.x87 != 0) return null;
    var w: Letters = .{
        .gp = if (@popCount(r.general) > 1) r.general & general(a) else r.general,
        .sse = if (@popCount(r.vector) > 1) r.vector & vectors(a) else r.vector,
        .mem = x.memory,
        .imm = x.immediate != null or x.symbol,
        .form = x.immediate orelse .any,
        .both = c.inout,
        .tied = if (c.tied) |t| t else null,
        .half = a.isBpf() and std.mem.findScalar(u8, text, 'w') != null,
    };
    switch (w.form) {
        .range => |y| {
            w.lo = y.min;
            w.hi = y.max;
        },
        else => {},
    }
    return w;
}

/// 32-bit ARM: the double registers among the first 16 that the clobber `name` is, one of q0 to q15;
/// null: it is another one. Nothing in the others lives on behind inline assembly.
pub fn quad(a: Arch, name: []const u8) ?u32 {
    if (!a.isArm() or name.len < 2 or name[0] != 'q') return null;
    const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
    return if (n < 8) @as(u32, 3) << @intCast(2 * n) else if (n < 16) 0 else null;
}

const testing = std.testing;

test "registers of the other processors" {
    try testing.expectEqual(@as(?u32, 0xc0), quad(.thumb, "q3"));
    try testing.expectEqual(@as(?u32, 0), quad(.arm, "q12"));
    try testing.expectEqual(@as(?u32, null), quad(.arm, "q16"));
    try testing.expectEqual(@as(?u32, null), quad(.aarch64, "q3"));
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("eax", try regName(.x86, Loc.gp(0), &buf));
    try testing.expectEqualStrings("d8", try regName(.arm, Loc.sse(8), &buf));
    try testing.expectEqualStrings("$r4", try regName(.loongarch64, Loc.gp(4), &buf));
    try testing.expectEqual(Named{ .loc = Loc.gp(17) }, named(.riscv64, "a7").?);
    try testing.expectEqual(Named{ .loc = Loc.gp(11) }, named(.loongarch64, "$a7").?);
    try testing.expectEqual(Named{ .loc = Loc.gp(7) }, named(.arm, "r7").?);
    try testing.expectEqual(Named{ .loc = Loc.gp(3) }, named(.x86, "ebx").?);
    try testing.expectEqual(null, named(.riscv64, "q9"));
    try testing.expectEqualStrings("i7", try regName(.sparc64, Loc.gp(31), &buf));
    try testing.expectEqualStrings("f6", try sizedName(.sparc64, Loc.sse(3), 8, &buf));
    try testing.expectEqualStrings("f7", try sizedName(.sparc64, Loc.sse(3), 4, &buf));
    try testing.expectEqualStrings("a2", try regName(.m68k, Loc.gp(10), &buf));
    try testing.expectEqual(Named{ .loc = Loc.gp(8) }, named(.sparc64, "o0").?);
    try testing.expectEqual(Named{ .loc = Loc.sse(9) }, named(.s390x, "v9").?);
    try testing.expectEqual(Named{ .loc = Loc.gp(2) }, named(.s390x, "r2").?);
    var text: [160]u8 = undefined;
    try testing.expectEqualStrings("\tstd Z+0, r24\n\tstd Z+1, r25\n", try storeText(.avr, Loc.gp(24), 2, Loc.gp(30), &text));
    try testing.expectEqualStrings("\t*(u64 *)(r2 + 0) = r3\n", try storeText(.bpfel, Loc.gp(3), 8, Loc.gp(2), &text));
    try testing.expectEqualStrings("\tst %f7, [%g2]\n", try storeText(.sparc64, Loc.sse(3), 4, Loc.gp(2), &text));
    try testing.expectEqualStrings("\tst %o0, [%g2]\n", try storeText(.sparc, Loc.gp(8), 4, Loc.gp(2), &text));
    try testing.expectEqualStrings("\tstg %r3, 0(%r2)\n", try storeText(.s390x, Loc.gp(3), 8, Loc.gp(2), &text));
}

test "letters of the other processors" {
    try testing.expectEqual(@as(u32, 1), letters(.x86, "=a").?.gp);
    try testing.expectEqual(@as(u32, 0xcf), letters(.x86, "r").?.gp);
    try testing.expectEqual(null, letters(.x86, "=A"));
    const i = letters(.riscv64, "rI").?;
    try testing.expect(i.imm and i.gp == 0xffff_fc00);
    try testing.expect(letters(.loongarch64, "=m").?.mem);
    try testing.expect(letters(.thumb, "+r").?.both);
    try testing.expect(letters(.bpfel, "=w").?.half and !letters(.bpfel, "=r").?.half);
}
