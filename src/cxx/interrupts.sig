//! @zpm/cxx: functions that an interrupt calls: x86 and RISC-V. (AVR's are written by its own printer,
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
        .riscv32, .riscv64 => if (params.len != 0) return m.fail(x.loc, "a function that an interrupt calls has no parameters", none),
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
        else => unreachable, // `before` refused it
    }
    try m.print("\t.size {s}, .-{s}\n", .{ name, name });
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
