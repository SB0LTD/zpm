//! @zpm/cxx: functions that an interrupt calls: x86, ARM, MIPS and RISC-V. (AVR's are written by its own printer,
//! and a Cortex-M calls any function.)
//!
//! The function itself is one like all others, under another name. What the processor jumps to is
//! assembly behind it: it keeps every register that a function may write, says where the processor
//! put its own part, and leaves with the instruction for the end of an interrupt.

const std = @import("std");
const base = @import("base.sig");
const module = @import("module.sig");

const none = base.none;
const Error = module.Error;
const Module = module.Module;
const Global = module.Global;

/// Before the function is written: the name for what the program wrote, or null for an ordinary
/// function.
pub fn before(m: *Module, g: *const Global) Error!?[]const u8 {
    const k = m.u.linkageOf(g.decl) orelse return null;
    if (k.interrupt == .no or m.arch == .avr) return null;
    // The processor keeps the registers, and returns by an address like any other.
    if (m.arch == .thumb and m.o.microcontroller) return null;
    const x = m.u.decl(g.decl).*;
    const t = &m.u.types;
    const params = t.params_of(x.ty);
    switch (m.arch) {
        .x86_64, .x86 => {
            if (!m.o.general_only) return m.fail(x.loc, "a function that an interrupt calls needs -mgeneral-regs-only", none);
            if (params.len != 1 and params.len != 2) return m.fail(x.loc, "a function that an interrupt calls has a pointer as its parameter, and the number of the error behind it if there is one", none);
            if (t.kind(params[0]) != .pointer) return m.fail(x.loc, "the first parameter of a function that an interrupt calls is a pointer", none);
        },
        .riscv32, .riscv64, .arm, .thumb => if (params.len != 0) return m.fail(x.loc, "a function that an interrupt calls has no parameters", none),
        .mips, .mipsel => {
            if (params.len != 0) return m.fail(x.loc, "a function that an interrupt calls has no parameters", none);
            if (m.o.mips_release < 2) return m.fail(x.loc, "functions that an interrupt calls need the second release of MIPS32", none);
            if (m.o.pic or m.o.pie) return m.fail(x.loc, "functions that an interrupt calls need -fno-pic on this processor", none);
        },
        else => return m.fail(x.loc, "functions that an interrupt calls are not supported on this processor", none),
    }
    if (t.kind(t.node(x.ty).a) != .void) return m.fail(x.loc, "a function that an interrupt calls gives nothing back", none);
    if (m.format != .elf or m.out == null) return m.fail(x.loc, "functions that an interrupt calls are known on ELF targets only", none);
    return try m.kept(try m.fmtText("{s}.body", .{g.link}));
}

/// Behind the function `body`, for `g`, which has its own name back.
pub fn after(m: *Module, g: *const Global, body_name: []const u8) Error!void {
    const name = try m.quoted(g.link);
    const body = try m.quoted(body_name);
    const x = m.u.decl(g.decl).*;
    try m.section(g.section orelse "", .text, m.o.function_sections, g.link);
    try m.alignTo(@max(g.alignment, 16));
    try m.linkage(g, name);
    if (m.arch == .thumb) try m.print("\t.thumb_func\n", .{});
    try m.print("\t.type {s},{c}function\n{s}:\n", .{ name, m.sigil(), name });
    const number = m.u.types.params_of(x.ty).len == 2;
    switch (m.arch) {
        .x86_64 => {
            const kept = [_][]const u8{ "rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11" };
            for (kept) |r| try m.print("\tpushq %{s}\n", .{r});
            // The processor began at a multiple of 16, with five words, or six with the number.
            if (number)
                try m.print("\tmovq 72(%rsp), %rsi\n\tleaq 80(%rsp), %rdi\n\tsubq $8, %rsp\n", .{})
            else
                try m.print("\tleaq 72(%rsp), %rdi\n", .{});
            try m.print("\tcld\n\tcall {s}\n", .{body});
            if (number) try m.print("\taddq $8, %rsp\n", .{});
            var i = kept.len;
            while (i > 0) {
                i -= 1;
                try m.print("\tpopq %{s}\n", .{kept[i]});
            }
            if (number) try m.print("\taddq $8, %rsp\n", .{});
            try m.print("\tiretq\n", .{});
        },
        .x86 => {
            try m.print("\tpushl %eax\n\tpushl %ecx\n\tpushl %edx\n\tpushl %ebp\n\tmovl %esp, %ebp\n\tandl $-16, %esp\n\tsubl $16, %esp\n", .{});
            if (number)
                try m.print("\tmovl 16(%ebp), %eax\n\tmovl %eax, 4(%esp)\n\tleal 20(%ebp), %eax\n", .{})
            else
                try m.print("\tleal 16(%ebp), %eax\n", .{});
            try m.print("\tmovl %eax, (%esp)\n\tcld\n\tcall {s}\n\tmovl %ebp, %esp\n\tpopl %ebp\n\tpopl %edx\n\tpopl %ecx\n\tpopl %eax\n", .{body});
            if (number) try m.print("\taddl $4, %esp\n", .{});
            try m.print("\tiret\n", .{});
        },
        .riscv32, .riscv64 => {
            const w = m.wordSize();
            const f: u32 = if (m.o.general_only) 0 else m.o.float_registers;
            // ra, t0 to t6 and a0 to a7; ft0 to ft11 and fa0 to fa7, and what tells how they round.
            const general = [_][]const u8{ "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7" };
            const size = std.mem.alignForward(u32, 16 * w + 20 * f + (if (f != 0) @as(u32, 8) else 0), 16);
            const round = 16 * w + 20 * f;
            try m.print("\taddi sp, sp, -{d}\n", .{size});
            for (general, 0..) |r, i| try m.print("\ts{c} {s}, {d}(sp)\n", .{ width(w), r, i * w });
            if (f != 0) {
                try m.print("\tfrcsr t0\n\tsw t0, {d}(sp)\n", .{round});
                try floats(m, 's', f, 16 * w);
            }
            try m.print("\tcall {s}\n", .{body});
            if (f != 0) {
                try floats(m, 'l', f, 16 * w);
                try m.print("\tlw t0, {d}(sp)\n\tfscsr t0\n", .{round});
            }
            // The last ones: what is above needs them once more.
            for (general, 0..) |r, i| try m.print("\tl{c} {s}, {d}(sp)\n", .{ width(w), r, i * w });
            const supervisor = m.u.linkageOf(g.decl).?.interrupt == .supervisor;
            try m.print("\taddi sp, sp, {d}\n\t{s}\n", .{ size, if (supervisor) "sret" else "mret" });
        },
        .arm, .thumb => {
            const doubles = if (m.o.general_only) 0 else m.o.doubles;
            // The address to go on at, as the processor gave it, is one instruction too far.
            if (m.u.linkageOf(g.decl).?.interrupt_kind == 0) try m.print("\tsub lr, lr, #4\n", .{});
            // The stack may be at a multiple of 4 only: r1 is what it was moved by.
            try m.print("\tpush {{r0, r1, r2, r3, r12, lr}}\n\tmov r0, sp\n\tand r1, r0, #4\n\tsub sp, sp, r1\n", .{});
            if (doubles != 0) {
                try m.print("\tvmrs r2, fpscr\n\tpush {{r1, r2}}\n\tvpush {{d0-d7}}\n", .{});
                if (doubles > 16) try m.print("\tvpush {{d16-d31}}\n", .{});
            } else try m.print("\tpush {{r1, r2}}\n", .{});
            try m.print("\tbl {s}\n", .{body});
            if (doubles > 16) try m.print("\tvpop {{d16-d31}}\n", .{});
            if (doubles != 0) try m.print("\tvpop {{d0-d7}}\n", .{});
            try m.print("\tpop {{r1, r2}}\n", .{});
            if (doubles != 0) try m.print("\tvmsr fpscr, r2\n", .{});
            // The state of what was interrupted comes back with the last one.
            try m.print("\tadd sp, sp, r1\n\tpop {{r0, r1, r2, r3, r12, lr}}\n\tsubs pc, lr, #0\n", .{});
        },
        .mips, .mipsel => try mips(m, body, m.u.linkageOf(g.decl).?.interrupt_kind),
        else => unreachable, // `before` refused it
    }
    try m.print("\t.size {s}, .-{s}\n", .{ name, name });
}
/// Those that are more urgent may come while the function runs, as with GCC. $26 and $27 are only for
/// interrupts: nothing is in them when others are let in.
fn mips(m: *Module, body: []const u8, kind: u8) Error!void {
    // $at, $v0 to $t9 without those that functions keep, and $ra.
    const general = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 24, 25, 31 };
    const products = m.o.mips_release < 6;
    const have: @TypeOf(m.o.mips_floats) = if (m.o.general_only) .none else m.o.mips_floats;
    // 16 bytes for the function's arguments; 18 registers; hi, lo, where to go on, status, fcsr.
    const own = 16;
    const more = own + 4 * general.len;
    const doubles = std.mem.alignForward(u32, more + 5 * 4, 8);
    const n: u32 = switch (have) {
        .none => 0,
        .even => 10,
        .all => 20,
    };
    const step: u32 = if (have == .even) 2 else 1;
    const size = doubles + 8 * n;
    try m.print("\t.set push\n\t.set noreorder\n\t.set noat\n\taddiu $29, $29, -{d}\n", .{size});
    for (general, 0..) |r, i| try m.print("\tsw ${d}, {d}($29)\n", .{ r, own + 4 * i });
    if (products) try m.print("\tmfhi $2\n\tmflo $3\n\tsw $2, {d}($29)\n\tsw $3, {d}($29)\n", .{ more, more + 4 });
    try m.print("\tmfc0 $26, $14\n\tmfc0 $27, $12\n\tsw $26, {d}($29)\n\tsw $27, {d}($29)\n", .{ more + 8, more + 12 });
    if (kind == 0) {
        // Its urgency becomes the processor's.
        try m.print("\tmfc0 $26, $13\n\tsrl $26, $26, 10\n\tins $27, $26, 10, 6\n", .{});
    } else try m.print("\tins $27, $0, 8, {d}\n", .{kind});
    // No longer in an exception, but in the kernel's mode; with the registers for floating point.
    try m.print("\tins $27, $0, 1, 4\n", .{});
    if (n != 0) try m.print("\tlui $26, 0x2000\n\tor $27, $27, $26\n", .{});
    try m.print("\tmtc0 $27, $12\n\tehb\n", .{});
    if (n != 0) {
        try m.print("\tcfc1 $2, $31\n\tsw $2, {d}($29)\n", .{more + 16});
        for (0..n) |i| try m.print("\tsdc1 $f{d}, {d}($29)\n", .{ i * step, doubles + 8 * i });
    }
    try m.print("\tjal {s}\n\tnop\n", .{body});
    if (n != 0) {
        for (0..n) |i| try m.print("\tldc1 $f{d}, {d}($29)\n", .{ i * step, doubles + 8 * i });
        try m.print("\tlw $2, {d}($29)\n\tctc1 $2, $31\n", .{more + 16});
    }
    // Nobody may come in between any more.
    try m.print("\tdi\n\tehb\n\tlw $26, {d}($29)\n\tmtc0 $26, $14\n", .{more + 8});
    if (products) try m.print("\tlw $2, {d}($29)\n\tlw $3, {d}($29)\n\tmthi $2\n\tmtlo $3\n", .{ more, more + 4 });
    for (general, 0..) |r, i| try m.print("\tlw ${d}, {d}($29)\n", .{ r, own + 4 * i });
    try m.print("\tlw $27, {d}($29)\n\taddiu $29, $29, {d}\n\tmtc0 $27, $12\n\tehb\n\teret\n\t.set pop\n", .{ more + 12, size });
}
fn floats(m: *Module, how: u8, size: u32, from: u32) Error!void {
    for (0..20) |i| {
        const temporary = i < 12;
        try m.print("\tf{c}{c} f{c}{d}, {d}(sp)\n", .{ how, width(size), @as(u8, if (temporary) 't' else 'a'), if (temporary) i else i - 12, from + i * size });
    }
}
fn width(n: u32) u8 {
    return if (n == 8) 'd' else 'w';
}
