//! @zpm/cxx: what `asm` statements have to know of the processors besides x86-64 and ARM64: the
//! names of their registers, which an operand may be given, and what the letters of a constraint
//! mean there (src/assembler/constraints.sig knows those).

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
const x86_64_names = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };

/// The register as an operand has it. `buf` has the text.
pub fn regName(a: Arch, loc: u32, buf: *[8]u8) error{Unsupported}![]const u8 {
    const x: Loc = @bitCast(loc);
    const gp = x.kind == .gp;
    return switch (a) {
        .x86_64 => if (gp) (if (x.n < 16) x86_64_names[x.n] else error.Unsupported) else print(buf, "xmm{d}", .{x.n}),
        .aarch64 => if (gp and x.n == 31) "sp" else print(buf, "{c}{d}", .{ @as(u8, if (gp) 'x' else 'v'), x.n }),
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

/// Writes down what an instruction calls the memory `off` bytes behind the address in register `p`.
fn address(a: Arch, p: []const u8, off: u32, buf: *[40]u8) error{Unsupported}![]const u8 {
    return switch (a) {
        .x86_64, .x86 => if (off == 0) std.fmt.bufPrint(buf, "(%{s})", .{p}) else std.fmt.bufPrint(buf, "{d}(%{s})", .{ off, p }),
        .aarch64, .arm, .thumb => if (off == 0) std.fmt.bufPrint(buf, "[{s}]", .{p}) else std.fmt.bufPrint(buf, "[{s}, #{d}]", .{ p, off }),
        .riscv64, .riscv32, .mips, .mipsel, .mips64, .mips64el, .powerpc, .powerpc64, .powerpc64le => std.fmt.bufPrint(buf, "{d}({s})", .{ off, p }),
        .loongarch64 => std.fmt.bufPrint(buf, "{s}, {d}", .{ p, off }),
        .s390x => std.fmt.bufPrint(buf, "{d}(%{s})", .{ off, p }),
        .sparc, .sparc64 => if (off == 0) std.fmt.bufPrint(buf, "[%{s}]", .{p}) else std.fmt.bufPrint(buf, "[%{s}+{d}]", .{ p, off }),
        .m68k => if (off == 0) std.fmt.bufPrint(buf, "(%{s})", .{p}) else std.fmt.bufPrint(buf, "({d},%{s})", .{ off, p }),
        .bpfel, .bpfeb => std.fmt.bufPrint(buf, "*(u64 *)({s} + {d})", .{ p, off }),
        else => return error.Unsupported,
    } catch error.Unsupported;
}

/// `size` bytes of a register, or all of it if that is no float, to the memory `off` bytes behind
/// the address in another; an error where nobody knows how.
pub fn storeText(a: Arch, loc: u32, size: u32, to: u32, off: u32, buf: *[160]u8) error{Unsupported}![]const u8 {
    const x: Loc = @bitCast(loc);
    const vec = x.kind != .gp;
    const small = size == 4;
    if (a == .avr) {
        // As many registers as there are bytes, and the address is in Z.
        var w: std.Io.Writer = .fixed(buf);
        for (0..size) |k| w.print("\tstd Z+{d}, r{d}\n", .{ off + k, x.n + k }) catch return error.Unsupported;
        return w.buffered();
    }
    var names: [2][8]u8 = undefined;
    var place: [40]u8 = undefined;
    const from = if (a == .aarch64 and vec) try print(&names[0], "q{d}", .{x.n}) else try sizedName(a, loc, size, &names[0]);
    const m = try address(a, try regName(a, to, &names[1]), off, &place);
    const wide = a.word() == 8;
    return switch (a) {
        .x86_64, .x86 => std.fmt.bufPrint(buf, "\t{s} %{s}, {s}\n", .{ if (vec) "movups" else if (wide) "movq" else "movl", from, m }),
        .aarch64 => std.fmt.bufPrint(buf, "\tstr {s}, {s}\n", .{ from, m }),
        // The name says whether it is a double, whatever is in it.
        .arm, .thumb => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) "vstr" else "str", from, m }),
        .riscv64, .riscv32 => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) (if (small) "fsw" else "fsd") else if (wide) "sd" else "sw", from, m }),
        .loongarch64 => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) (if (small) "fst.s" else "fst.d") else "st.d", from, m }),
        .mips, .mipsel, .mips64, .mips64el => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) (if (small) "swc1" else "sdc1") else if (wide) "sd" else "sw", from, m }),
        .powerpc, .powerpc64, .powerpc64le => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) (if (small) "stfs" else "stfd") else if (wide) "std" else "stw", from, m }),
        .s390x => std.fmt.bufPrint(buf, "\t{s} %{s}, {s}\n", .{ if (vec) (if (small) "ste" else "std") else "stg", from, m }),
        .sparc, .sparc64 => std.fmt.bufPrint(buf, "\t{s} %{s}, {s}\n", .{ if (vec) (if (small) "st" else "std") else if (wide) "stx" else "st", from, m }),
        .m68k => std.fmt.bufPrint(buf, "\t{s} %{s}, {s}\n", .{ if (!vec) "move.l" else if (small) "fmove.s" else "fmove.d", from, m }),
        .bpfel, .bpfeb => std.fmt.bufPrint(buf, "\t{s} = {s}\n", .{ m, from }),
        else => return error.Unsupported,
    } catch error.Unsupported;
}

/// From one register to another of its kind. `size`: of a float.
pub fn moveText(a: Arch, to: u32, from: u32, size: u32, buf: *[160]u8) error{Unsupported}![]const u8 {
    const vec = @as(Loc, @bitCast(from)).kind != .gp;
    const small = size == 4;
    var names: [2][8]u8 = undefined;
    const t = try sizedName(a, to, size, &names[0]);
    const f = try sizedName(a, from, size, &names[1]);
    return switch (a) {
        .x86_64, .x86 => std.fmt.bufPrint(buf, "\t{s} %{s}, %{s}\n", .{ if (vec) "movaps" else if (a == .x86) "movl" else "movq", f, t }),
        .aarch64 => if (vec) std.fmt.bufPrint(buf, "\tmov {s}.16b, {s}.16b\n", .{ t, f }) else std.fmt.bufPrint(buf, "\tmov {s}, {s}\n", .{ t, f }),
        .arm, .thumb => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) "vmov.f64" else "mov", t, f }),
        .riscv64, .riscv32 => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (!vec) "mv" else if (small) "fmv.s" else "fmv.d", t, f }),
        .loongarch64 => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (!vec) "move" else if (small) "fmov.s" else "fmov.d", t, f }),
        .mips, .mipsel, .mips64, .mips64el => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (!vec) "move" else if (small) "mov.s" else "mov.d", t, f }),
        .powerpc, .powerpc64, .powerpc64le => std.fmt.bufPrint(buf, "\t{s} {s}, {s}\n", .{ if (vec) "fmr" else "mr", t, f }),
        .s390x => std.fmt.bufPrint(buf, "\t{s} %{s}, %{s}\n", .{ if (vec) "ldr" else "lgr", t, f }),
        // The older ones move only halves.
        .sparc => if (vec and !small)
            std.fmt.bufPrint(buf, "\tfmovs %{s}, %{s}\n\tfmovs %f{d}, %f{d}\n", .{ f, t, 2 * @as(Loc, @bitCast(from)).n + 1, 2 * @as(Loc, @bitCast(to)).n + 1 })
        else
            std.fmt.bufPrint(buf, "\t{s} %{s}, %{s}\n", .{ if (vec) "fmovs" else "mov", f, t }),
        .sparc64 => std.fmt.bufPrint(buf, "\t{s} %{s}, %{s}\n", .{ if (!vec) "mov" else if (small) "fmovs" else "fmovd", f, t }),
        .m68k => std.fmt.bufPrint(buf, "\t{s} %{s}, %{s}\n", .{ if (vec) "fmove.x" else "move.l", f, t }),
        .bpfel, .bpfeb => std.fmt.bufPrint(buf, "\t{s} = {s}\n", .{ t, f }),
        else => return error.Unsupported,
    } catch error.Unsupported;
}

/// Values of more bytes than the code generator puts into a register: `long double` of m68k, and
/// the vectors of PowerPC. Text next to the `asm` moves them, from or to the address in `p`.
pub fn wideText(a: Arch, n: u32, p: u32, store: bool, buf: *[160]u8) error{Unsupported}![]const u8 {
    var name: [8]u8 = undefined;
    const at = try regName(a, p, &name);
    return switch (a) {
        .m68k => if (store) std.fmt.bufPrint(buf, "\tfmove.x %fp{d}, (%{s})\n", .{ n, at }) else std.fmt.bufPrint(buf, "\tfmove.x (%{s}), %fp{d}\n", .{ at, n }),
        .powerpc, .powerpc64, .powerpc64le => std.fmt.bufPrint(buf, "\t{s} {d}, 0, {s}\n", .{ if (store) "stvx" else "lvx", n, at }),
        .x86_64, .x86 => if (store) std.fmt.bufPrint(buf, "\tmovq %mm{d}, (%{s})\n", .{ n, at }) else std.fmt.bufPrint(buf, "\tmovq (%{s}), %mm{d}\n", .{ at, n }),
        else => return error.Unsupported,
    } catch error.Unsupported;
}

/// A value in two registers.
pub const Pairs = struct {
    /// How far the second one is behind the first.
    step: u8 = 1,
    /// Bits that the number of the first one has not.
    zero: u8 = 1,
};
/// Null: this processor has no such thing. The first one has what comes first in memory.
pub fn pairs(a: Arch, vec: bool) ?Pairs {
    if (vec) return switch (a) {
        // f0 and f2, f1 and f3, f4 and f6
        .s390x => .{ .step = 2, .zero = 2 },
        .powerpc, .powerpc64, .powerpc64le => .{ .zero = 0 },
        // The halves of q0, and of the registers for quadruple numbers.
        .arm, .thumb, .sparc, .sparc64 => .{},
        else => null,
    };
    return switch (a) {
        .aarch64, .arm, .thumb, .riscv64, .riscv32, .mips, .mipsel, .mips64, .mips64el => .{},
        .powerpc, .powerpc64, .powerpc64le, .s390x, .sparc, .sparc64, .m68k => .{},
        else => null,
    };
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

/// The register of `pointers(a).frame` to the word `off` bytes above the stack pointer, or back from there: around
/// a text that uses it for something else. Null: there is no such text for this processor yet.
pub fn frameText(a: Arch, store: bool, off: u32, buf: *[160]u8) ?[]const u8 {
    const r, const st, const ld = switch (a) {
        .x86_64 => .{ "rbp", "movq", "movq" },
        .x86 => .{ "rbp", "movl", "movl" },
        .aarch64 => .{ "x29", "str", "ldr" },
        .arm => .{ "r11", "str", "ldr" },
        .thumb => .{ "r7", "str", "ldr" },
        .riscv64 => .{ "s0", "sd", "ld" },
        .riscv32 => .{ "s0", "sw", "lw" },
        else => return null,
    };
    const op = if (store) st else ld;
    return switch (a) {
        .x86_64, .x86 => if (store)
            std.fmt.bufPrint(buf, "\t{s} %{s}, {d}(%rsp)\n", .{ op, r, off }) catch null
        else
            std.fmt.bufPrint(buf, "\t{s} {d}(%rsp), %{s}\n", .{ op, off, r }) catch null,
        .riscv64, .riscv32 => std.fmt.bufPrint(buf, "\t{s} {s}, {d}(sp)\n", .{ op, r, off }) catch null,
        else => std.fmt.bufPrint(buf, "\t{s} {s}, [sp, #{d}]\n", .{ op, r, off }) catch null,
    };
}
test frameText {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("\tmovq %rbp, 8(%rsp)\n", frameText(.x86_64, true, 8, &buf).?);
    try std.testing.expectEqualStrings("\tmovl 0(%rsp), %rbp\n", frameText(.x86, false, 0, &buf).?);
    try std.testing.expectEqualStrings("\tldr r7, [sp, #4]\n", frameText(.thumb, false, 4, &buf).?);
    try std.testing.expectEqualStrings("\tsw s0, 12(sp)\n", frameText(.riscv32, true, 12, &buf).?);
    try std.testing.expect(frameText(.s390x, true, 0, &buf) == null);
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
/// Those of them that can hold an address.
pub fn addresses(a: Arch) u32 {
    return if (a == .m68k) general(a) & 0xff00 else general(a);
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
    if (a == .riscv64 or a == .riscv32) {
        for ([_][]const u8{ "vl", "vtype", "vxsat", "vxrm", "vcsr", "fflags", "frm", "fcsr" }) |x| if (eql(u8, name, x)) return .nothing;
        // No value is in a vector register.
        if (name.len > 1 and name[0] == 'v') return if (number(name[1..], 32) != null) .nothing else null;
    }
    const bare = if (name.len > 0 and name[0] == '$') name[1..] else name;
    if (a == .loongarch64) {
        if (std.mem.startsWith(u8, bare, "fcc") or std.mem.startsWith(u8, bare, "fcsr")) return .nothing;
        // The float registers are the first halves of these.
        if (std.mem.startsWith(u8, bare, "vr") or std.mem.startsWith(u8, bare, "xr")) return .{ .loc = Loc.sse(number(bare[2..], 32) orelse return null) };
    }
    if (a.isMips()) {
        for ([_][]const u8{ "hi", "lo", "fcc", "fcr", "ac", "cc" }) |x| if (std.mem.startsWith(u8, bare, x)) return .nothing;
    }
    // The number alone, as GCC counts them.
    if (a.isPpc() or a == .s390x) if (number(name, 64)) |n| {
        const gps: u32 = if (a == .s390x) 16 else 32;
        if (n < gps) return .{ .loc = Loc.gp(n) };
        return if (a == .s390x) null else .{ .loc = Loc.sse(n - 32) };
    };
    if (a == .s390x and name.len > 1 and name[0] == 'a' and number(name[1..], 16) != null) return .nothing;
    if (a.isPpc()) {
        // cr2, cr3 and cr4 belong to the calling function.
        for ([_][]const u8{ "cr0", "cr1", "cr5", "cr6", "cr7", "ctr", "lr", "xer", "ca", "fpscr", "vscr", "vrsave", "spefscr" }) |x| if (eql(u8, name, x)) return .nothing;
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
        for ([_][]const u8{ "icc", "xcc", "ccr", "fcc", "fcc0", "fcc1", "fcc2", "fcc3", "y", "asi", "gsr" }) |x| if (eql(u8, name, x)) return .nothing;
        // Those behind %f31 have no value in them.
        if (constraints.byName(name, .sparc64)) |x| if (x.vector >> 16 != 0) return .nothing;
    }
    if (a == .m68k and (eql(u8, name, "ccr") or eql(u8, name, "fpiar"))) return .nothing;
    if (a == .avr and eql(u8, name, "sreg")) return .nothing;
    if (a.isArm()) {
        if (eql(u8, name, "fp")) return .{ .loc = Loc.gp(11) };
        for ([_][]const u8{ "fpscr", "vfpcc", "apsrq", "apsrge" }) |x| if (eql(u8, name, x)) return .nothing;
        // Two single ones in each of the first 16 double ones.
        if (name.len > 1 and (name[0] == 's' or name[0] == 'd')) {
            const n = std.fmt.parseInt(u32, name[1..], 10) catch 99;
            if (n < 32 and name[0] == 's') return .{ .loc = Loc.sse(n / 2) };
            if (n >= 16 and n < 32) return .nothing;
        }
    }
    const own = archOf(a) orelse return null;
    var found = constraints.byName(name, own);
    if (found == null and (a == .loongarch64 or a.isMips()) and name.len > 0 and name.len < 8 and name[0] != '$') {
        // These have names with a sign and without.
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

/// A decimal number below `end`, and nothing else.
fn number(text: []const u8, end: u32) ?u32 {
    if (text.len == 0 or text.len > 2) return null;
    for (text) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (n < end) n else null;
}

/// What one alternative of a constraint allows.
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
    /// 32-bit x86: `A`, edx and eax together for 8 bytes.
    pair: bool = false,
    /// The top of the x87 stack or the place below; any place of it.
    st: ?u3 = null,
    any_st: bool = false,
    /// PowerPC: a register for vectors; x86: one of MMX.
    wide: bool = false,
};
/// Or null for one that is not supported.
pub fn letters(a: Arch, text: []const u8) ?Letters {
    const own = archOf(a) orelse return null;
    var diag: assembler.Diag = .{};
    const c = constraints.parse(text, own, &diag) catch return null;
    if (c.flag.len != 0 or c.named.len != 0) return null;
    const x = c.alternatives()[0];
    const r = x.registers;
    if (r.mask != 0) return null;
    var w: Letters = .{
        .gp = if (@popCount(r.general) > 1) r.general & general(a) else r.general,
        .sse = if (@popCount(r.vector) > 1) r.vector & vectors(a) else r.vector,
        .mem = x.memory,
        .imm = x.immediate != null or x.symbol,
        .form = x.immediate orelse .any,
        .both = c.inout,
        .tied = if (c.tied) |t| t else null,
        .half = a.isBpf() and std.mem.findScalar(u8, text, 'w') != null,
        .pair = a == .x86 and std.mem.findScalar(u8, text, 'A') != null,
        .st = if (r.x87 == 1) 0 else if (r.x87 == 2) 1 else null,
        .any_st = r.x87 > 2,
        .wide = x.wide or r.mmx != 0,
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
    try testing.expectEqualStrings("\tstd Z+0, r24\n\tstd Z+1, r25\n", try storeText(.avr, Loc.gp(24), 2, Loc.gp(30), 0, &text));
    try testing.expectEqualStrings("\t*(u64 *)(r2 + 0) = r3\n", try storeText(.bpfel, Loc.gp(3), 8, Loc.gp(2), 0, &text));
    try testing.expectEqualStrings("\tst %f7, [%g2]\n", try storeText(.sparc64, Loc.sse(3), 4, Loc.gp(2), 0, &text));
    try testing.expectEqualStrings("\tst %o0, [%g2]\n", try storeText(.sparc, Loc.gp(8), 4, Loc.gp(2), 0, &text));
    try testing.expectEqualStrings("\tstg %r3, 0(%r2)\n", try storeText(.s390x, Loc.gp(3), 8, Loc.gp(2), 0, &text));
    try testing.expectEqualStrings("\tstd %f2, 8(%r2)\n", try storeText(.s390x, Loc.sse(2), 8, Loc.gp(2), 8, &text));
    try testing.expectEqualStrings("\tstr r3, [r2, #4]\n", try storeText(.arm, Loc.gp(3), 4, Loc.gp(2), 4, &text));
    try testing.expectEqualStrings("\tmovl %edx, 4(%ecx)\n", try storeText(.x86, Loc.gp(2), 4, Loc.gp(1), 4, &text));
    try testing.expectEqualStrings("\tmovq %rdx, 8(%rcx)\n", try storeText(.x86_64, Loc.gp(2), 8, Loc.gp(1), 8, &text));
    try testing.expectEqualStrings("\tstr q2, [x1]\n", try storeText(.aarch64, Loc.sse(2), 16, Loc.gp(1), 0, &text));
    try testing.expectEqualStrings("\tmr 0, 14\n", try moveText(.powerpc64, Loc.gp(0), Loc.gp(14), 8, &text));
    try testing.expectEqualStrings("\tlgr %r1, %r2\n", try moveText(.s390x, Loc.gp(1), Loc.gp(2), 8, &text));
    try testing.expectEqualStrings("\tmove.l %d2, %d1\n", try moveText(.m68k, Loc.gp(1), Loc.gp(2), 4, &text));
    try testing.expectEqualStrings("\tfmovs %f2, %f0\n\tfmovs %f3, %f1\n", try moveText(.sparc, Loc.sse(0), Loc.sse(1), 8, &text));
    try testing.expectEqualStrings("\tmov x9, sp\n", try moveText(.aarch64, Loc.gp(9), Loc.gp(31), 8, &text));
    try testing.expectEqualStrings("\tlvx 3, 0, 14\n", try wideText(.powerpc64le, 3, Loc.gp(14), false, &text));
    try testing.expectEqualStrings("\tmovq %mm2, (%rcx)\n", try wideText(.x86_64, 2, Loc.gp(1), true, &text));
    for ([_][]const u8{ "v0", "v31", "vl", "vxrm" }) |x| try testing.expectEqual(Named{ .nothing = {} }, named(.riscv64, x).?);
    try testing.expectEqual(null, named(.riscv64, "v32"));
    try testing.expectEqual(Named{ .loc = Loc.gp(12) }, named(.powerpc64, "12").?);
    try testing.expectEqual(Named{ .loc = Loc.sse(1) }, named(.powerpc64, "33").?);
    try testing.expectEqual(Named{ .loc = Loc.gp(14) }, named(.s390x, "14").?);
    try testing.expectEqual(Named{ .loc = Loc.gp(31) }, named(.mips, "ra").?);
}

test "letters of the other processors" {
    try testing.expectEqual(@as(u32, 1), letters(.x86, "=a").?.gp);
    try testing.expectEqual(@as(u32, 0xcf), letters(.x86, "r").?.gp);
    try testing.expect(letters(.x86, "=A").?.pair and letters(.x86, "=A").?.gp == 5);
    try testing.expectEqual(@as(?u3, 0), letters(.x86, "=t").?.st);
    try testing.expectEqual(@as(?u3, 1), letters(.x86, "u").?.st);
    try testing.expect(letters(.x86, "fm").?.any_st and letters(.x86, "fm").?.mem);
    try testing.expect(letters(.x86, "y").?.wide and !letters(.x86, "x").?.wide);
    try testing.expectEqual(null, letters(.x86, "k"));
    try testing.expect(letters(.powerpc64le, "=wa").?.wide and letters(.powerpc64, "v").?.sse == 0);
    const i = letters(.riscv64, "rI").?;
    try testing.expect(i.imm and i.gp == 0xffff_fc00);
    try testing.expect(letters(.loongarch64, "=m").?.mem);
    try testing.expect(letters(.thumb, "+r").?.both);
    try testing.expect(letters(.bpfel, "=w").?.half and !letters(.bpfel, "=r").?.half);
}
