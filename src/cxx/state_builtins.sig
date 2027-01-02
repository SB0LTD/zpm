//! @zpm/cxx: built-in functions of GNU C about the state of the processor and the stack:
//! `__builtin_setjmp`, frames of callers, the direction of rounding, and the bits of a float.
//! gnu.sig has the names and calls these.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lower = @import("lower.sig");
const variadic = @import("variadic.sig");

const V = opt.ir.V;
const Ty = opt.ir.Ty;
const Loc = opt.ir.Loc;
const none = base.none;
const Error = lower.Error;
const Lower = lower.Lower;
const Value = lower.Value;

/// Something like setjmp is about to be called.
pub fn twice(l: *Lower, i: u32) Error!void {
    if (l.m.arch.isWasm() or l.m.arch.isBpf()) return l.no(i, "functions that return twice, like setjmp, are not supported on this processor");
    if (l.g.what == .coroutine) return l.no(i, "functions that return twice, like setjmp, are not supported in coroutines");
    l.twice = true;
}

/// Five words: the frame pointer, where to go on, the stack pointer. No register keeps anything:
/// whoever comes back finds the function's own variables in memory (`Lower.twice`), and what it has
/// to give back to its caller in the places it saved them to.
pub fn setJump(l: *Lower, i: u32, arg: u32) Error!Value {
    const x86_64 = "\tmovq %rbp, (%rax)\n\tleaq 1f(%rip), %rcx\n\tmovq %rcx, 8(%rax)\n\tmovq %rsp, 16(%rax)\n\txorl %eax, %eax\n\tjmp 2f\n1:\tendbr64\n\tmovl $1, %eax\n2:\n";
    const x86 = "\tmovl %ebp, (%eax)\n\tmovl $1f, 4(%eax)\n\tmovl %esp, 8(%eax)\n\txorl %eax, %eax\n\tjmp 2f\n1:\tendbr32\n\tmovl $1, %eax\n2:\n";
    // `hint #36` is `bti j`.
    const aarch64 = "\tadr x1, 1f\n\tmov x2, sp\n\tstr x29, [x0]\n\tstr x1, [x0, #8]\n\tstr x2, [x0, #16]\n\tmov w0, #0\n\tb 2f\n1:\thint #36\n\tmov w0, #1\n2:\n";
    try twice(l, i);
    const p = (try l.expr(arg)).v;
    const How = struct { text: []const u8, gp: u32, sse: u32 };
    const how: How = switch (l.m.arch) {
        .x86_64 => .{ .text = x86_64, .gp = 0xffff & ~@as(u32, (1 << 4) | (1 << 5)), .sse = 0xffff },
        .x86 => if (l.m.o.pic or l.m.o.pie) return l.no(i, "__builtin_setjmp in code for any address is not supported on this processor") else .{ .text = x86, .gp = 0xff & ~@as(u32, (1 << 4) | (1 << 5)), .sse = 0xff },
        .aarch64 => .{ .text = aarch64, .gp = 0x5fff_ffff & ~@as(u32, 1 << 18), .sse = std.math.maxInt(u32) },
        else => return l.no(i, "__builtin_setjmp is not supported on this processor; setjmp of the C library works"),
    };
    const r = try l.blob(how.text, &.{.{ p, Loc.gp(0) }}, .{ .gp = how.gp, .sse = how.sse, .ret = .{ .{ .ty = .i32, .loc = Loc.gp(0) }, .{} } });
    return .{ .v = r[0] };
}
pub fn longJump(l: *Lower, i: u32, arg: u32) Error!Value {
    const p = (try l.expr(arg)).v;
    const text: []const u8 = switch (l.m.arch) {
        .x86_64 => "\tmovq 8(%rax), %rcx\n\tmovq (%rax), %rbp\n\tmovq 16(%rax), %rsp\n\tjmp *%rcx\n",
        .x86 => "\tmovl 4(%eax), %ecx\n\tmovl (%eax), %ebp\n\tmovl 8(%eax), %esp\n\tjmp *%ecx\n",
        .aarch64 => "\tldr x1, [x0, #8]\n\tldr x29, [x0]\n\tldr x2, [x0, #16]\n\tmov sp, x2\n\tbr x1\n",
        else => return l.no(i, "__builtin_longjmp is not supported on this processor; longjmp of the C library works"),
    };
    _ = try l.blob(text, &.{.{ p, Loc.gp(0) }}, .{ .gp = 0b110, .noreturn_ = true });
    return .none;
}

/// The frame address (`back` false) or the return address of a caller, `level` functions up.
pub fn frameOf(l: *Lower, i: u32, level: i128, back: bool) Error!V {
    if (level < 0 or level > 64) return l.no(i, "this level is not supported");
    const a = l.m.arch;
    if (a.isMips() or a == .sparc or a == .sparc64 or a.isWasm() or a.isBpf() or a == .avr) return l.no(i, "the frame of a caller is not supported on this processor");
    var p = try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 1 });
    // The frame pointer the caller had and the return address: at the frame pointer and behind it,
    // or, on RISC-V and LoongArch, below it the other way round.
    const w: i64 = l.word();
    // PowerPC: the word at the stack pointer is the caller's one, and that is where a function
    // keeps its return address. z/Architecture: the same, and r14 is 112 bytes above.
    const link = if (a.isPpc() and w == 8) 16 else if (a == .s390x) 112 else w;
    const below = a == .riscv64 or a == .riscv32 or a == .loongarch64 or a == .loongarch32;
    for (0..@intCast(level)) |_| p = try l.load(l.ptr, .{ .p = p, .off = if (below) -2 * w else 0 }, false);
    return if (back) l.load(l.ptr, .{ .p = p, .off = if (below) -w else link }, false) else p;
}
/// What the unwinder calls the frame: where the stack pointer was before the call.
pub fn frameStart(l: *Lower, i: u32) Error!Value {
    if (l.m.arch.isWasm() or l.m.arch.isBpf()) return l.no(i, "this built-in function is not supported on this processor");
    if (l.m.arch == .avr) return .{ .v = try l.incoming() };
    const p = try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 1 });
    if (l.m.arch.isPpc() or l.m.arch == .sparc or l.m.arch == .sparc64) return .{ .v = p };
    return .{ .v = try l.binc(.add, l.ptr, p, variadic.stackArguments(l, l.va.on)) };
}

fn register(l: *Lower, text: []const u8, ty: Ty, n: u32) Error!V {
    return (try l.blob(text, &.{}, .{ .ret = .{ .{ .ty = ty, .loc = Loc.gp(n) }, .{} } }))[0];
}

/// The same as 32 bits, whatever a register has.
fn low(l: *Lower, text: []const u8, n: u32) Error!V {
    const v = try register(l, text, l.ptr, n);
    return if (l.ptr == .i32) v else l.conv(.trunc, .i32, .i64, v);
}

/// `FLT_ROUNDS`: 0 to zero, 1 to the nearest, 2 up, 3 down. Without registers for floats there is
/// only one direction.
pub fn rounding(l: *Lower, i: u32) Error!Value {
    const t: Ty = .i32;
    // The nearest, to zero, up, down.
    const usual = 0b11_10_00_01;
    // For each number the processor has, two bits of the answer.
    if (l.m.o.soft) return .{ .v = try l.con(t, 1) };
    const how: struct { V, i64 } = switch (l.m.arch) {
        .x86_64, .x86 => blk: {
            const place = try l.temp(8, 8);
            _ = try l.blob(if (l.m.arch == .x86_64) "\tfnstcw (%rax)\n" else "\tfnstcw (%eax)\n", &.{.{ try l.addr(place), Loc.gp(0) }}, .{});
            const w = try l.conv(.zext, t, .i16, try l.load(.i16, place, false));
            break :blk .{ try l.binc(.@"and", t, try l.binc(.shr, t, w, 10), 3), 0b00_10_11_01 };
        },
        .aarch64 => .{ try l.binc(.@"and", t, try l.binc(.shr, t, try l.conv(.trunc, t, .i64, try register(l, "\tmrs x0, fpcr\n", .i64, 0)), 22), 3), 0b00_11_10_01 },
        .arm, .thumb => if (l.abi == .aapcs_vfp) .{ try l.binc(.@"and", t, try l.binc(.shr, t, try register(l, "\tvmrs r0, fpscr\n", t, 0), 22), 3), 0b00_11_10_01 } else return .{ .v = try l.con(t, 1) },
        .riscv64, .riscv32 => switch (l.abi) {
            .lp64f, .lp64d, .ilp32f, .ilp32d => .{ try l.binc(.@"and", t, try low(l, "\tfrrm a0\n", 10), 3), 0b10_11_00_01 },
            else => return .{ .v = try l.con(t, 1) },
        },
        .loongarch64, .loongarch32 => switch (l.abi) {
            .lp64f, .lp64d, .ilp32f, .ilp32d => .{ try l.binc(.@"and", t, try l.binc(.shr, t, try low(l, "\tmovfcsr2gr $a0, $fcsr0\n", 4), 8), 3), usual },
            else => return .{ .v = try l.con(t, 1) },
        },
        .mips, .mipsel, .mips64, .mips64el => .{ try l.binc(.@"and", t, try low(l, "\tcfc1 $2, $31\n", 2), 3), usual },
        .s390x => .{ try l.binc(.@"and", t, try low(l, "\tefpc %r2\n", 2), 3), usual },
        .powerpc, .powerpc64, .powerpc64le => blk: {
            const place = try l.temp(8, 8);
            _ = try l.blob("\tmffs 0\n\tstfd 0, 0(3)\n", &.{.{ try l.addr(place), Loc.gp(3) }}, .{ .sse = 1 });
            break :blk .{ try l.binc(.@"and", t, try l.load(t, .{ .p = place.p, .off = place.off + if (l.isBig()) @as(i64, 4) else 0 }, false), 3), usual };
        },
        // There is no other direction.
        .wasm32, .wasm64, .avr => return .{ .v = try l.con(t, 1) },
        .bpfel, .bpfeb => return l.no(i, "there are no floating point numbers on this processor"),
        .sparc, .sparc64 => blk: {
            const place = try l.temp(8, 8);
            _ = try l.blob("\tst %fsr, [%o0]\n", &.{.{ try l.addr(place), Loc.gp(8) }}, .{});
            break :blk .{ try l.binc(.shr, t, try l.load(t, place, false), 30), usual };
        },
        .m68k => .{ try l.binc(.@"and", t, try l.binc(.shr, t, try register(l, "\tfmove.l %fpcr, %d0\n", t, 0), 4), 3), 0b10_11_00_01 },
    };
    const r = try l.binc(.@"and", t, try l.bin(.shr, t, try l.con(t, how[1]), try l.binc(.shl, t, how[0], 1)), 3);
    return .{ .v = r };
}

pub fn cycles(l: *Lower, i: u32) Error!Value {
    const how: struct { []const u8, u32 } = switch (l.m.arch) {
        .aarch64 => .{ "\tmrs x0, pmccntr_el0\n", 0 },
        .riscv64 => .{ "\trdcycle a0\n", 10 },
        .powerpc64, .powerpc64le => .{ "\tmftb 3\n", 3 },
        else => return l.no(i, "the counter of cycles is not supported on this processor"),
    };
    return .{ .v = try register(l, how[0], .i64, how[1]) };
}

/// Whether the number `x` is of one of the kinds that the bits of `mask` stand for: signaling, quiet,
/// then infinite, normal, small and 0 with a sign, and backwards without. Its bits are looked at,
/// and nothing is calculated with it.
pub fn isClass(l: *Lower, i: u32, x: u32, mask: u32) Error!Value {
    const ty = l.u.tree(x).ty;
    const v = (try l.expr(x)).v;
    // The bits of the infinite one and of the smallest with an exponent.
    const form: struct { t: Ty, inf: i64, least: i64 } = switch (l.repOf(ty)) {
        .half => if (l.u.types.kind(ty) == .bf16) .{ .t = .i16, .inf = 0x7f80, .least = 0x0080 } else .{ .t = .i16, .inf = 0x7c00, .least = 0x0400 },
        .flt => |f| if (f == .f32) .{ .t = .i32, .inf = 0x7f80_0000, .least = 0x0080_0000 } else .{ .t = .i64, .inf = 0x7ff0_0000_0000_0000, .least = 0x0010_0000_0000_0000 },
        else => return l.no(i, "this function for numbers of this type is not supported yet"),
    };
    const t = form.t;
    const b = if (l.repOf(ty) == .half) v else try l.conv(.bitcast, t, l.repOf(ty).flt, v);
    const inf = try l.con(t, form.inf);
    const least = try l.con(t, form.least);
    const zero = try l.con(t, 0);
    // A number of 64 bits is no operand of an instruction.
    const a = try l.bin(.@"and", t, b, try l.con(t, @as(i64, std.math.maxInt(i64)) >> @intCast(64 - t.bits())));
    const minus = try l.cmp(.slt, t, b, zero);
    const plus = try l.binc(.xor, .i8, minus, 1);
    var r = try l.con(.i8, 0);
    for (0..10) |k| {
        if ((mask >> @intCast(k)) & 1 == 0) continue;
        const what: usize = if (k < 6) k else 11 - k;
        const c = switch (what) {
            0, 1 => blk: {
                const nan = try l.cmp(.ugt, t, a, inf);
                const bit = try l.bin(.@"and", t, a, try l.con(t, form.least >> 1));
                break :blk try l.bin(.@"and", .i8, nan, try l.cmp(if ((what == 1) != l.m.oldNans()) .ne else .eq, t, bit, zero));
            },
            2 => try l.cmp(.eq, t, a, inf),
            3 => try l.bin(.@"and", .i8, try l.cmp(.uge, t, a, least), try l.cmp(.ult, t, a, inf)),
            4 => try l.bin(.@"and", .i8, try l.cmp(.ne, t, a, zero), try l.cmp(.ult, t, a, least)),
            else => try l.cmp(.eq, t, a, zero),
        };
        r = try l.bin(.@"or", .i8, r, if (k < 2) c else try l.bin(.@"and", .i8, c, if (k < 6) minus else plus));
    }
    return .{ .v = try l.conv(.zext, .i32, .i8, r) };
}
